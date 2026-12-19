# frozen_string_literal: true

require "faraday"
require "json"
require "time"
require "uri"

module Fizzy
  # HTTP client layer with retry, backoff, and caching support.
  # This is an internal class used by Client; you typically don't use it directly.
  class Http
    # Default User-Agent header
    USER_AGENT = "fizzy-sdk-ruby/#{VERSION} (api:#{API_VERSION})".freeze

    # The statuses a Location rides on.
    REDIRECT_STATUSES = [ 301, 302, 303, 307, 308 ].freeze

    # Faraday's :json request middleware, except that a body that reads (a
    # RequestBody's stream, an IO) passes through as its bytes: :json would
    # otherwise encode the IO object itself whenever the Content-Type is JSON.
    # @api private
    class JsonUnlessStream < Faraday::Request::Json
      def on_request(env)
        super unless env[:body].respond_to?(:read)
      end
    end

    # Ends a request the hooks saw start exactly once: on its own outcome, or,
    # when an exception (a cancellation) cut it short, with that exception.
    # @api private
    class RequestPair
      def initialize(hooks)
        @hooks = hooks
        @info = nil
        @ended = false
      end

      def start(info)
        @hooks.on_request_start(info)
        @info = info
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def on_request_end(info, result)
        unless @ended
          @ended = true
          @hooks.on_request_end(info, result)
        end
      end

      def abandon(error)
        if @info
          duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
          on_request_end(@info, RequestResult.new(duration: duration, error: error))
        end
      end
    end

    # Whether a Cache-Control value carries the only-if-cached directive. Read
    # as bytes: a header value need not be valid UTF-8.
    # @api private
    def self.only_if_cached?(value)
      value.is_a?(String) && value.b.split(",").any? { |directive| directive.strip.casecmp?("only-if-cached") }
    end

    # A Location's origin (scheme://host, and the port when not the scheme's
    # default), resolved against the request URL when relative; nil when
    # absent or unparsable. Nothing of its path, query or userinfo.
    # @api private
    def self.location_origin(location, url)
      if location.is_a?(String) && !location.strip.empty?
        uri = url ? URI.join(url.to_s, location.strip) : URI.parse(location.strip)
        port = uri.port == uri.default_port ? "" : ":#{uri.port}"
        uri.scheme && uri.host && !uri.host.empty? ? "#{uri.scheme.downcase}://#{uri.host.downcase}#{port}" : nil
      end
    rescue URI::Error, ArgumentError
      nil
    end

    # @param config [Config] configuration settings
    # @param token_provider [TokenProvider, nil] token provider (deprecated, use auth_strategy)
    # @param auth_strategy [AuthStrategy, nil] authentication strategy
    # @param hooks [Hooks] observability hooks
    # @param faraday [#call, nil] called with the API Faraday::Connection as it
    #   is built, after the SDK's own middleware and adapter: the app's
    #   transport seam (middleware, an adapter), which reads each call's
    #   {RequestOptions} from +env.request.context[RequestOptions::CONTEXT_KEY]+
    # @param executor [#call, nil] the app's request executor ({Executor});
    #   when given, every API request goes through it and this stack's auth,
    #   retry and transport step aside
    # @param cache [Cache, nil] the SDK's ETag store (basecamp-sdk SPEC §17),
    #   used by this stack's GETs; never with an app executor, whose cache is
    #   its own
    # @param storage_faraday [#call, nil] opt-in: called with the one-call
    #   upload's storage connection, after the SDK's Net::HTTP adapter, to
    #   replace it ({#build_storage_client})
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil, executor: nil,
      cache: nil, storage_faraday: nil)
      raise ArgumentError, "faraday must respond to #call" unless faraday.nil? || faraday.respond_to?(:call)
      raise ArgumentError, "storage_faraday must respond to #call" \
        unless storage_faraday.nil? || storage_faraday.respond_to?(:call)

      @config = config
      @executor = executor
      @cache = executor ? nil : cache
      @configure_faraday = faraday
      @configure_storage = storage_faraday
      @auth_strategy = auth_strategy || BearerAuth.new(token_provider)
      @token_provider = token_provider || (@auth_strategy.is_a?(BearerAuth) ? @auth_strategy.token_provider : nil)
      @hooks = hooks || NoopHooks.new
      @faraday = build_faraday_client
      @storage_stall_timeout = STORAGE_STALL_TIMEOUT
      @storage_tls_timeout = STORAGE_TLS_TIMEOUT
      @storage = build_storage_client
      @fresh_after = FreshAfterJar.new
      @idempotency = Idempotency::Support.new
      @idempotency_probe = nil
      @idempotency_clock = -> { Time.now }
    end

    # @return [String] the configured base URL
    def base_url
      @config.base_url
    end

    # The read-your-writes jar this client's calls capture into and send
    # from (README, "Read-your-writes tokens"); see {Client#fresh_after}.
    # @return [FreshAfterJar]
    attr_reader :fresh_after

    # What this client knows about its API origin's handling of
    # Idempotency-Key (README, "Idempotency keys"), held for its lifetime,
    # never persisted.
    # @api private
    # @return [Idempotency::Support]
    attr_reader :idempotency

    # The probe a keyed create sends after a lost response while support is
    # unknown: called with no arguments, it makes one GetMyIdentity through
    # the generated method on this client. {Client} installs it when there is
    # no app executor; without one there is no probe.
    # @api private
    attr_writer :idempotency_probe

    # The clock a minted key's time comes from (a callable answering a Time).
    # @api private
    attr_writer :idempotency_clock

    # One call's read-your-writes and idempotency state, decided once when
    # the call (one page of a walk) is built, before any retry or 401 replay:
    # - headers: what the SDK adds after its own headers and before the
    #   caller's (Fresh-After and its Cache-Control, a minted Idempotency-Key);
    # - key: the Idempotency-Key a keyed create sends, the caller's or minted;
    # - block: the keyed create's declared retry block ({KeyedOperations});
    # - minted: the SDK minted that key (a refused one is resent without it);
    # - probed: the call has sent its one probe;
    # - probe: the call is the probe, which goes once and reads only support;
    # - capture: false for a cache-only read, whose answer no origin gave,
    #   for a request off the API origin, whose answer is not read, and for
    #   the probe, which captures nothing but support;
    # - observe: the call's answers say whether the origin honours keys (on
    #   the API origin, not cache-only);
    # - require: the freshness mode is :require on a read.
    # @api private
    Call = Struct.new(:headers, :key, :block, :minted, :probed, :probe, :capture, :observe,
      :require, keyword_init: true) do
      # The same call as the one request a refused minted key is resent as:
      # no key, nothing to retry or probe for.
      def keyless
        dup.tap do |call|
          call.headers = headers.reject { |name, _| name.casecmp?("Idempotency-Key") }.freeze
          call.key = nil
          call.block = nil
          call.minted = false
        end
      end
    end

    # Whether +url+ may use plain http under this client's policy, the one its
    # base URL was admitted by: a localhost-class host, or one of the config's
    # development_http_hosts ({Security.permits_cleartext?}). The HTTPS
    # exemption only; it says nothing about origin.
    # @param url [String]
    # @return [Boolean]
    def permits_cleartext?(url)
      Security.permits_cleartext?(url, @config.development_http_hosts)
    end

    # Performs a GET request.
    # @param path [String] URL path
    # @param params [Hash] query parameters
    # @param operation [OperationInfo, nil] the service call this belongs to, for an app executor
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def get(path, params: {}, operation: nil, request_options: nil)
      request(:get, path, params: params, operation: operation, request_options: request_options)
    end

    # Performs a GET request to an absolute URL. The URL must be on the
    # configured base URL's origin, as every absolute URL must ({#build_url}):
    # the request carries the client's credential.
    # @param url [String] absolute URL on the base URL's origin
    # @param params [Hash] query parameters
    # @return [Response]
    def get_absolute(url, params: {})
      request(:get, url, params: params)
    end

    # Performs a POST request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior (true for idempotent POSTs)
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      request(:post, path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a PUT request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def put(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      request(:put, path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a PATCH request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def patch(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      request(:patch, path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a DELETE request.
    # @param path [String] URL path
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def delete(path, retryable: nil, operation: nil, request_options: nil)
      request(:delete, path, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a POST request with raw binary data.
    # Used for file uploads.
    # @param path [String] URL path
    # @param body [String, IO, RequestBody] raw binary data; a {RequestBody}
    #   is read as it is sent, reporting progress when it has +on_progress+
    # @param content_type [String] MIME content type
    # @param operation [OperationInfo, nil] the service call this belongs to, for an app executor
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post_raw(path, body:, content_type:, operation: nil, request_options: nil)
      RequestOptions.check!(request_options)
      url = build_url(path)
      if @executor
        execute_app(:post, url, raw_body: body, content_type: content_type, operation: operation,
          request_options: request_options)
      else
        # A raw post is no generated create: it carries no Idempotency-Key,
        # but its answer's Fresh-After is captured as any API response's.
        single_request_raw(:post, url, body: body, content_type: content_type, attempt: 1,
          request_options: request_options, call: begin_call(:post, url, request_options: request_options))
      end
    end

    # One request as the default executor sends it ({DefaultExecutor#call}):
    # the request's URL (refused off the API origin, as {#build_url} refuses
    # any), method, headers and body as given, authenticated
    # here, retried as its {RetryPolicy} says (derived from +idempotent+ when
    # it carries none) when it is idempotent, and sent once when it is not,
    # whatever its policy; its values in the Faraday context and its configure
    # run. Returns the final response whatever its status; a transport
    # failure that outlives the retries, or a refusal, raises its
    # {Fizzy::Error}.
    # @api private
    # @param request [ExecutorRequest]
    # @return [ExecutorResponse]
    def execute_default(request)
      url = default_executor_url!(request.url.to_s)
      method = request.method.to_s.downcase.to_sym
      options = request.request_options
      options = nil if options.nil? || options.empty?
      # The call's cache policy as its directive (basecamp-sdk SPEC §13 "Cache
      # Policy and Reactive Reads"): this stack has no store answering
      # locally, so a GET whose options say cache-only or network-only carries
      # only-if-cached or no-cache even when the handed request was built
      # without it (by hand, or by a wrapper that changed the policy). A
      # Cache-Control the request already carries wins.
      directive = CachePolicy.directive(method, options)
      base_headers = directive && request.header("Cache-Control").nil? ? \
        request.headers.merge("Cache-Control" => directive) : request.headers
      policy = request.retry_policy || \
        RetryPolicy.for(retried: request.idempotent?, cap: @config.max_retries, base_delay: @config.base_delay)
      # Resent only when idempotent, as the ordinary stack resends: a policy
      # granting a write more attempts does not make a lost answer safe to
      # repeat.
      retried = request.idempotent? && policy.max_attempts > 1
      body = request.body
      # A skip_auth request (MagicLinkFlow's) goes out on its own Cookie, with
      # no strategy run on any attempt and no token refreshed on its 401.
      skip_auth = request.skip_auth?
      # A keyed create's Idempotency-Key (README, "Idempotency keys"): the
      # client built it idempotent while the origin honours keys, so a 409
      # idempotency_in_progress is retried like a 503, and the key rides
      # every attempt as one of the request's headers.
      key = keyed_request_key(request)
      response = begin
        if body.is_a?(RequestBody) && !(body.bytes? && body.on_progress.nil?)
          # A stream, a file, or bytes whose progress is reported as they go
          # out: opened afresh for each attempt, so retried like any request
          # when it can be opened again (not an IO that cannot seek back).
          if retried && body.rereadable?
            request_with_retry(method, url, raw_body: body, request_options: options, \
              base_headers: base_headers, policy: policy, skip_auth: skip_auth, key: key)
          else
            single_request_raw(method, url, body: body, content_type: nil, attempt: 1, \
              request_options: options, base_headers: base_headers, skip_auth: skip_auth)
          end
        elsif retried
          request_with_retry(method, url, body: body&.data, request_options: options, \
            base_headers: base_headers, policy: policy, skip_auth: skip_auth, key: key)
        else
          single_request(method, url, params: {}, body: body&.data, attempt: 1, \
            request_options: options, base_headers: base_headers, skip_auth: skip_auth)
        end
      rescue Fizzy::Error => e
        # A mapped status is handed back as the response it was; anything
        # else (a transport failure, a refusal) is the executor's error, a
        # keyed create's carrying its key as the default stack's does.
        e.instance_variable_get(:@executor_response) || raise(key ? keyed_error(e, key) : e)
      end

      # The URL Faraday sent (configure or a middleware may have moved it
      # within the origin), so a walk resolves a relative Link against it.
      response.is_a?(ExecutorResponse) ? response : \
        ExecutorResponse.new(status: response.status, headers: response.headers, body: response.body.to_s,
          url: response.url)
    end

    # The URL a default-executor request may go to. It is the one entry that
    # does not come through #request: an app wrapping the executor builds the
    # request and may point it anywhere, and it carries this client's
    # credential. So it passes {#build_url}'s check before anything is sent,
    # except that a localhost URL (without userinfo) is taken as it is, as
    # basecamp-sdk's credential-origin check takes one: the shipped executor
    # conformance suite serves its cases from 127.0.0.1 and runs against an
    # app's DefaultExecutor configured for the real API. That latitude is
    # localhost's alone: a listed development host goes through {#build_url},
    # which excuses it from HTTPS but holds it to the base URL's origin.
    # @raise [UsageError] for a URL off the API origin
    def default_executor_url!(url)
      Security.localhost?(url) && !Security.userinfo?(url) ? url : build_url(url)
    end

    # Fetches all pages of a paginated resource.
    #
    # Each request goes through the page read's {#fetch_page}, and each Link rel="next" is resolved and origin-checked by the same helper
    # the page read uses ({#next_page_url}), so the two cannot disagree about
    # what page 1 or the next page is.
    # @param path [String] initial URL path
    # @param params [Hash] query parameters
    # @param request_options [RequestOptions, nil] per-call options carried to
    #   the transport on every page's request
    # @yield [Hash] each item from the response
    # @return [Enumerator] if no block given
    def paginate(path, params: {}, operation: nil, request_options: nil, &block)
      # Checked at the call, before the lazy return: a stray Hash is refused
      # where it was passed, not when the Enumerator is first iterated.
      RequestOptions.check!(request_options)
      return to_enum(:paginate, path, params: params, operation: operation, request_options: request_options) unless block

      url = build_url(path)
      page = 1
      @hooks.on_paginate(url, page)
      response, items = fetch_page(url, params: params, page: page, operation: operation, request_options: request_options)

      loop do
        items.each(&block)

        next_url = next_page_url(response, url)
        break if next_url.nil? || page >= @config.max_pages

        page += 1
        @hooks.on_paginate(next_url, page)
        response, items = fetch_page(next_url, params: {}, page: page, operation: operation,
          request_options: request_options)
        url = next_url
      end
    end

    # Reads ONE page of a link-paginated resource with exactly one request (the
    # page sibling of {#paginate}; README, "Single-page reads").
    #
    # With no continuation (nil or empty) it sends the walk's own first request:
    # +path+ with +params+. With one, it sends a GET to the continuation
    # verbatim and ignores +params+; +path+ then only scopes it: the
    # continuation's path must be the path of the first request +path+ builds
    # (step 2c), or {UsageError} is raised. A page read never fires
    # +on_paginate+ (that hook reports a walk following pages); the request
    # hooks still fire, and the generated sibling's operation hooks name the
    # walking operation. The
    # continuation is checked before any request: it must be an absolute URL
    # (scheme and host) on the configured base URL's origin, or {UsageError} is
    # raised. The returned page's +next+ is the response's Link rel="next"
    # target resolved against the request URL; one off the request's origin
    # raises the same {APIError} the walk raises. The GET gets the walk's retry
    # policy.
    #
    # @param path [String] the walk's initial URL path
    # @param params [Hash] query parameters of the first request
    # @param continuation [String, nil] a previous page's +next+; nil or empty
    #   reads the first page
    # @param request_options [RequestOptions, nil] per-call options for the one request
    # @return [Page] this page's items, continuation and X-Total-Count
    # @raise [UsageError] when the continuation is not an absolute same-origin
    #   URL on the path +path+ builds, or when the first page's +path+ is an
    #   absolute URL
    def read_page(path, params: {}, continuation: nil, operation: nil, request_options: nil)
      RequestOptions.check!(request_options)
      first_url = build_url(first_page_path!(path))

      if continuation.nil? || continuation == ""
        url = first_url
        response, items = fetch_page(url, params: params, page: 1, operation: operation, request_options: request_options)
      else
        url = validate_continuation!(continuation, first_url: first_url)
        response, items = fetch_page(url, params: {}, page: "continued", operation: operation,
          request_options: request_options)
      end

      Page.new(items: items, next_continuation: next_page_url(response, url),
        total_count: parse_total_count(response.headers))
    end

    # The statuses the storage hop resends (with network errors): rate
    # limiting and the gateway failures. A 500 is not: unlike an API request,
    # the storage service answers it for a request it judged and failed.
    STORAGE_RETRY_STATUSES = [ 429, 502, 503, 504 ].freeze

    # Names in direct_upload.headers the transport frames itself.
    STORAGE_FRAMING_HEADERS = %w[host content-length transfer-encoding connection].freeze

    # The storage hop's bounds, in seconds (README "Uploads"). Constants, not
    # configuration: Config#timeout bounds API requests, never this PUT, and
    # nothing bounds the PUT as a whole, so a large file on a slow link still
    # goes. Each bound is a wait in which no byte moves.
    # The TCP connect (Net::HTTP's open_timeout).
    STORAGE_CONNECT_TIMEOUT = 30
    # Each TLS handshake: the storage host's, and an https proxy's.
    STORAGE_TLS_TIMEOUT = 10
    # Net::HTTP's write_timeout and read_timeout: each wait for the socket to
    # take more of the file (a proxy's CONNECT included), for the answer once
    # the file is sent, and for each read of it. Every byte that moves re-arms
    # it, and time spent reading the caller's source is outside it.
    STORAGE_STALL_TIMEOUT = 120

    # @api private
    # The one-call upload's storage hop: a PUT of +body+ to the
    # direct_upload.url a CreateDirectUpload answered (README "Uploads").
    #
    # Not an API request, so none of the API stack: never the app executor,
    # never the auth strategy (no Authorization, no Cookie), no caller request
    # options, no ETag store, no request hooks, and nothing of the +faraday:+
    # seam, its adapter included. It runs on the SDK's own Net::HTTP
    # connection ({#build_storage_client}), same origin or not: the URL authenticates itself (Active Storage's Disk
    # token, or an S3 presigned query). basecamp-sdk never follows the URL
    # (bc3 has an sgid route for the PUT); Fizzy has no API route for it, so
    # this follows it, and nothing else.
    #
    # Sends +headers+ (direct_upload.headers, but for the framing ones) with
    # the SDK's User-Agent and an exact Content-Length, never chunked. A 3xx
    # is an error carrying its status; its Location is never dialled. A
    # network failure and 429/502/503/504 are resent from the first byte with
    # the same headers, under +Config#max_retries+ (total attempts, floored
    # at one) and its backoff, a Retry-After winning. It is bounded wherever
    # no bytes move, never as a whole (the STORAGE_* constants), and a lapse
    # is a NetworkError naming its phase, resent as any other. Each attempt
    # reopens the
    # source and sends at most +length+ bytes; a storage 2xx is the upload's
    # success. Storage checks the bytes against the Content-MD5 and length the
    # create fixed, so a source changed since it was hashed is refused there
    # (a 4xx, surfaced). A source that ends early or fails to read is a
    # UsageError, never resent. The URL is a credential: no error renders
    # more than its origin, and none keeps the transport's exception, which can.
    # @param url [String] the checked direct_upload.url
    # @param headers [Hash{String => String}] direct_upload.headers, checked
    # @param body [RequestBody] rereadable, opened afresh for each attempt
    # @param length [Integer] the exact byte count the create declared
    # @param on_progress [#call, nil] (sent, total) as bytes go out; a resend
    #   starts again from (0, total)
    # @param first_io [#read, nil] the source already opened (the upload's
    #   probe of a second opening), sent by the first attempt; closed here
    #   as an opened body is
    # @return [void]
    # @raise [Fizzy::Error] the mapped status, or a NetworkError
    def put_direct_upload(url, headers:, body:, length:, on_progress: nil, first_io: nil)
      sent_headers = storage_headers(headers, length)
      max_attempts = [ @config.max_retries.to_i, 1 ].max
      attempt = 0
      done = false
      until done
        attempt += 1
        on_progress&.call(0, length) if attempt > 1
        error, retry_after = storage_attempt(url, sent_headers, body, length, on_progress,
          attempt == 1 ? first_io : nil)
        if error.nil?
          done = true
        elsif attempt < max_attempts && storage_resent?(error)
          sleep(calculate_delay(attempt, retry_after))
        else
          raise error, cause: nil
        end
      end
    end

    private

    # One page's GET (with the GET retry policy) and its parse, shared by the
    # walk and the page read: both send page 1 as build_url(path) with +params+
    # and every later page as a bare GET to its URL.
    # @return [Array(Response, Object)] response, parsed items
    def fetch_page(url, params:, page:, operation: nil, request_options: nil)
      response = get(url, params: params, operation: operation, request_options: request_options)
      Security.check_body_size!(response.body, Security::MAX_RESPONSE_BODY_BYTES)

      begin
        [ response, JSON.parse(response.body) ]
      rescue JSON::ParserError => e
        raise Fizzy::APIError.new(
          "Failed to parse paginated response (page #{page}): #{Security.truncate(e.message)}"
        )
      end
    end

    # The response's Link rel="next" target resolved against the URL that
    # answered ({Response#url}: where the default stack sent the request once
    # configure or a transport middleware rewrote it, or the final URL an app
    # executor reports when it followed a redirect; +request_url+ when there is
    # none), or nil when there is no link. Shared by the walk (before following
    # it) and the page read (before handing it out). The origin is checked
    # against +request_url+, the URL this SDK asked for, never the answered one:
    # wherever the page came from, only a link on the API origin is followed.
    # @raise [APIError] when the resolved URL is not same-origin with +request_url+
    def next_page_url(response, request_url)
      raw = parse_next_link(response.headers["Link"])
      next_url = raw && Security.resolve_url(response.url || request_url, raw)

      if next_url && !Security.same_origin?(next_url, request_url)
        raise Fizzy::APIError.new(
          "Cross-origin pagination link rejected; refusing to follow " \
          "from #{Security.truncate(request_url.to_s)} to #{Security.truncate(next_url.to_s)}"
        )
      end

      next_url
    end

    # A continuation is caller-held input, so it is checked before any request:
    # an absolute https URL (or http where {#build_url} allows it) on the
    # configured base URL's origin. The scheme is matched case-sensitively in
    # its canonical lowercase form, so the URL that
    # passes here is the URL sent. Its path must also be +first_url+'s, the
    # first request this call's path parameters build (README, "Single-page
    # reads", step 2c), compared exactly as URI reports each, percent-encoding
    # kept, so one saved from another list, operation or account is refused
    # rather than read as this call's page.
    # @param first_url [String] the first page's URL, as {#build_url} builds it
    # @return [String] the continuation, unchanged
    # @raise [UsageError] otherwise
    def validate_continuation!(continuation, first_url:)
      uri = continuation.is_a?(String) ? URI.parse(continuation) : nil
      # URI.parse downcases the scheme, so the literal prefix is checked too.
      absolute = uri && continuation.start_with?("https://", "http://") && !uri.host.to_s.empty?

      # No message echoes the continuation: a stored URL may carry a token into
      # logs. The cross-origin refusal names its origin only.
      if !absolute
        raise Fizzy::UsageError.new("Page continuation must be an absolute http(s) URL")
      elsif !Security.same_origin?(continuation, @config.base_url)
        port = uri.port == uri.default_port ? "" : ":#{uri.port}"
        raise Fizzy::UsageError.new(
          "Page continuation is not on the configured base URL's origin: #{uri.scheme}://#{uri.host}#{port}"
        )
      elsif uri.path != url_path(first_url)
        raise Fizzy::UsageError.new(
          "Page continuation is for another list: its path is not the one this call's path parameters build"
        )
      else
        continuation
      end
    rescue URI::Error
      raise Fizzy::UsageError.new("Page continuation is not a valid URL")
    end

    # +url+'s path as URI reports it (percent-encoding kept), or nil when it
    # does not parse, which no continuation's path equals.
    def url_path(url)
      URI.parse(url).path
    rescue URI::Error
      nil
    end

    # The first page's +path+ must be a path on the configured base URL: an
    # absolute URL would send this client's credentials to whatever host it
    # names, past the origin check a continuation gets. Only a checked
    # continuation may be absolute. The message does not echo the path, which
    # may carry a token.
    # @return [String] the path, unchanged
    # @raise [UsageError] when it is not a String or carries a scheme and authority
    def first_page_path!(path)
      if !path.is_a?(String) || path.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
        raise Fizzy::UsageError.new(
          "Page read path must be a path on the configured base URL, not an absolute URL; " \
          "pass a page's next as the continuation"
        )
      end

      path
    end

    # X-Total-Count as a non-negative Integer, or nil when it is absent or not
    # a plain decimal once surrounding whitespace is trimmed (a page read tells
    # "absent" from "zero").
    def parse_total_count(headers)
      raw = (headers["X-Total-Count"] || headers["x-total-count"])
      digits = raw.is_a?(String) ? raw.strip : nil
      digits&.match?(/\A\d+\z/) ? digits.to_i : nil
    end

    def build_faraday_client
      Faraday.new(url: @config.base_url) do |f|
        f.options.timeout = @config.timeout
        f.options.open_timeout = 10
        f.use JsonUnlessStream
        f.response :raise_error
        f.adapter Faraday.default_adapter
        # The app's hook runs last, so a middleware it adds sits inside the
        # SDK's (after :json encoding and the owned headers, before the
        # adapter) and sees the final request and env.request.context; an
        # f.adapter call here replaces the default one set above.
        @configure_faraday&.call(f)
      end
    end

    # Keeps a presigned URL's query byte for byte. Faraday otherwise decodes a
    # request's query into params and re-encodes it, which sorts keys, folds
    # repeats and re-escapes: any of which breaks a signature over it.
    module VerbatimQuery
      KEY = "query"

      def self.decode(query)
        query.nil? || query.empty? ? {} : { KEY => query }
      end

      def self.encode(params)
        params[KEY]
      end
    end
    private_constant :VerbatimQuery

    # The storage hop's connection: the SDK's own, on Net::HTTP, built up
    # from nothing. Nothing of the API connection reaches it (not its
    # adapter or the adapter's construction arguments, TLS options,
    # middleware or default headers), since an app's adapter can authenticate,
    # log or follow redirects itself. Connection.new, not Faraday.new, so
    # Faraday.default_connection_options stays out too; Faraday picks the
    # environment's proxy for each URL (its no_proxy included). Net::HTTP
    # follows no redirect. An app that needs another transport for storage
    # opts in with +storage_faraday:+, called last with this connection, and
    # owns what its adapter then does.
    #
    # Its bounds are the STORAGE_* constants, never Config#timeout (the API's):
    # open_timeout for the TCP connect, read_timeout and write_timeout for
    # every later wait, and {StorageNetHTTP} for the TLS handshake and a
    # proxy's CONNECT. None is a cap on the whole PUT. {StorageAnswered}
    # keeps a status that arrived when its body then stalls.
    def build_storage_client
      tls = @storage_tls_timeout
      Faraday::Connection.new(nil) do |f|
        f.options.open_timeout = STORAGE_CONNECT_TIMEOUT
        f.options.read_timeout = @storage_stall_timeout
        f.options.write_timeout = @storage_stall_timeout
        f.options.params_encoder = VerbatimQuery
        f.use StorageAnswered
        # The adapter's block gets each request's Net::HTTP once its timeouts
        # are set (faraday-net_http's configure_request).
        f.adapter(:net_http) { |http| http.extend(StorageNetHTTP).storage_tls_timeout = tls }
        @configure_storage&.call(f)
      end
    end

    # The test seam for the storage hop's bounds, never configuration: tests
    # and the conformance runner (its storageStallTimeoutMs) shorten the stall
    # bound, and tests the TLS bound, so a PUT held open past them fails in
    # under a second. It rebuilds the storage connection, calling
    # +storage_faraday:+ again.
    # @param stall [Numeric, nil] seconds, replacing STORAGE_STALL_TIMEOUT
    # @param tls [Numeric, nil] seconds, replacing STORAGE_TLS_TIMEOUT
    def override_storage_timeouts(stall: nil, tls: nil)
      @storage_stall_timeout = stall if stall
      @storage_tls_timeout = tls if tls
      @storage = build_storage_client
    end

    # Each storage Net::HTTP is extended with this (net-http 0.9/0.10,
    # whose #connect runs both TLS handshakes through Net::Protocol's
    # ssl_socket_connect(socket, @open_timeout)).
    module StorageNetHTTP
      attr_writer :storage_tls_timeout

      private

      # A proxy's CONNECT is written and read under write_timeout and
      # read_timeout, inside #connect, and nothing else in #connect is: its
      # lapse is the connection's, so it is raised as Net::OpenTimeout, which
      # names the phase.
      #
      # The kernel's own Errno::ETIMEDOUT here is the connection's too (the
      # TCP connect already converts its own), where mid-transfer it would
      # name no phase.
      def connect
        super
      rescue Net::ReadTimeout, Net::WriteTimeout, Errno::ETIMEDOUT
        raise Net::OpenTimeout, "timed out connecting"
      end

      # Net::HTTP gives each handshake a fresh open_timeout, so TCP and TLS
      # would stack; the handshake gets the TLS bound instead (or the
      # open_timeout, when that is shorter).
      def ssl_socket_connect(socket, timeout)
        super(socket, timeout ? [ timeout, @storage_tls_timeout ].min : @storage_tls_timeout)
      end
    end
    private_constant :StorageNetHTTP

    # The storage answer's status is the upload's result: once it has
    # arrived, a body that then stalls (Net::ReadTimeout while it is read)
    # ends the read and the status stands, as storage has decided.
    # faraday-net_http 3.x (the gemspec's floor) saves the status and
    # headers on the env before it reads the body; 2.x saved them after.
    class StorageAnswered < Faraday::Middleware
      def call(env)
        @app.call(env)
      rescue Faraday::TimeoutError => e
        raise unless env.status && e.wrapped_exception.is_a?(Net::ReadTimeout)

        Faraday::Response.new(env)
      end
    end
    private_constant :StorageAnswered

    # The PUT's headers, built once and sent on every attempt: the SDK's
    # User-Agent (unless the answer names one), every direct_upload header
    # as given but the framing ones, and the exact Content-Length.
    def storage_headers(given, length)
      headers = given.any? { |name, _| name.casecmp?("user-agent") } ? {} : { "User-Agent" => USER_AGENT }
      given.each do |name, value|
        headers[name] = value unless STORAGE_FRAMING_HEADERS.include?(name.downcase)
      end
      headers["Content-Length"] = length.to_s
      headers.freeze
    end

    # One storage PUT. Returns [nil, nil] on a 2xx, else [error, retry_after]:
    # the status mapped as the API's are (no token refresh on a 401, and no
    # message from the body, which a storage service can fill with the
    # request it refused), a NetworkError, or a UsageError for a source that
    # failed. Every one is built from fixed text, the status and the URL's
    # origin; none keeps the exception it came from, whose message or request
    # can render the URL. +io+: the source already opened for this attempt.
    #
    # The reader's source failure is this attempt's own, and is read only
    # when the attempt failed: then it decides, however the transport carried
    # it (Faraday's Net::HTTP adapter wraps a read's IOError as a connection
    # failure), and is never resent. So is a reopening that raised: a
    # resend's body.open failing is the source's failure too.
    def storage_attempt(url, headers, body, length, on_progress, io)
      reader = nil
      opening = false
      payload = if length.zero?
        ""
      elsif body.bytes? && on_progress.nil?
        # The SDK's frozen copy: the bytes hashed, byte for byte.
        body.data
      else
        opening = true
        io ||= body.open
        opening = false
        reader = RequestBody::ExactReader.new(io, length: length, on_progress: on_progress)
      end
      response = @storage.run_request(:put, url, payload, headers)
      error, retry_after = storage_outcome(response.status, response.headers || {})
      error && reader&.failure ? [ source_failure(reader.failure), nil ] : [ error, retry_after ]
    rescue StandardError => e
      failure = opening ? e : reader&.failure
      [ failure ? source_failure(failure) : attempt_failure(e, url), nil ]
    ensure
      # A close that fails must not turn storage's answer into a raw error.
      begin
        io.close if io && body.close_after_send? && io.respond_to?(:close)
      rescue StandardError
        nil
      end
    end

    # A storage attempt's exception that was not the source's, mapped.
    def attempt_failure(error, url)
      phase = storage_timeout_phase(error)
      if phase
        # Go's phrases, in every SDK.
        Fizzy::NetworkError.new("The upload to #{Security.origin(url)} timed out while #{phase}")
      elsif error.is_a?(Faraday::Error)
        message = error.is_a?(Faraday::TimeoutError) ? "Request timed out" : "Connection failed"
        Fizzy::NetworkError.new("#{message} sending the upload to #{Security.origin(url)}")
      else
        # Anything else the transport raised: named by class alone, and not
        # resent.
        Fizzy::APIError.new("The upload to #{Security.origin(url)} failed (#{error.class})")
      end
    end

    # The phase a Net::HTTP timeout lapsed in, from the exception
    # faraday-net_http wrapped (Net::OpenTimeout as ConnectionFailed, the
    # rest as TimeoutError), or nil when it was not one. A read timeout is
    # always the wait for the answer: once its status has come,
    # {StorageAnswered} keeps it.
    def storage_timeout_phase(error)
      case error.is_a?(Faraday::Error) && error.wrapped_exception
      when Net::OpenTimeout then "connecting to the storage service"
      when Net::WriteTimeout then "sending the file"
      when Net::ReadTimeout then "waiting for the storage service to answer"
      end
    end

    # The source's own failure during an attempt: a UsageError, not resent.
    def source_failure(failure)
      if failure.is_a?(RequestBody::ExactReader::SourceShort)
        Fizzy::UsageError.new("The upload's source changed after it was hashed: it #{failure.message}, so " \
          "its last bytes were not sent", hint: "Start a new upload once the file stops changing.")
      else
        Fizzy::UsageError.new("The upload's source failed while it was read (#{failure.class}); it was not resent")
      end
    end

    # The words every SDK gives a storage refusal that carried no hint.
    STORAGE_HINTS = {
      403 => "The storage service refused the upload: its URL has expired, or the request didn't match the " \
             "size, type or checksum it was made for. Start a new upload.",
      404 => "The upload's URL has expired or was never valid. Start a new upload.",
      422 => "The file sent didn't match the size, type or checksum its upload was created with."
    }.freeze

    def storage_outcome(status, headers)
      if status >= 200 && status < 300
        [ nil, nil ]
      else
        error = map_status(status, nil, headers, refresh_on_401: false)
        hint = STORAGE_HINTS[status]
        # map_status built it with no body, so a hint it carries is its
        # class's default (a 403's), which counts as none.
        error.instance_variable_set(:@hint, hint) if hint
        [ error, parse_retry_after(headers["Retry-After"] || headers["retry-after"]) ]
      end
    end

    # A network failure, or one of the resent statuses.
    def storage_resent?(error)
      error.is_a?(Fizzy::NetworkError) || STORAGE_RETRY_STATUSES.include?(error.http_status)
    end

    def request(method, path, params: {}, body: nil, retryable: nil, operation: nil, request_options: nil)
      RequestOptions.check!(request_options)
      url = build_url(path)
      should_retry = retried?(method, retryable)

      if @executor
        execute_app(method, url, params: params, json_body: body, retryable: retryable, operation: operation, \
          request_options: request_options)
      else
        call = begin_call(method, url, operation: operation, request_options: request_options)
        # A keyed create (README, "Idempotency keys") runs the retry loop
        # under its declared block, which reads at each decision whether the
        # origin honours keys: while it does not, the create is sent once, as
        # every create was. The probe is a GET sent once, around the store.
        response = with_idempotency_key(call) do |sending|
          if sending.probe
            single_request(method, url, params: params, body: body, attempt: 1, request_options: request_options,
              call: sending)
          elsif @cache && method == :get
            stored_get(url, params: params, retried: should_retry, request_options: request_options, call: sending)
          elsif sending.key
            request_with_retry(method, url, params: params, body: body, request_options: request_options, \
              policy: keyed_policy(sending.block, retryable), call: sending)
          elsif should_retry
            request_with_retry(method, url, params: params, body: body, request_options: request_options,
              call: sending)
          else
            single_request(method, url, params: params, body: body, attempt: 1, request_options: request_options,
              call: sending)
          end
        end
        require_fresh!(call, response)
      end
    end

    # Whether the default stack retries a request: every method but POST,
    # unless the operation says otherwise.
    def retried?(method, retryable)
      retryable.nil? ? (method != :post) : retryable
    end

    # Builds a call's state (see {Call}) for a request to +url+. Run once per
    # call (per page of a walk), outside the retry and 401 replay loops, so
    # every attempt carries the same tokens and the same key.
    def begin_call(method, url, operation: nil, request_options: nil)
      options = request_options || RequestOptions::EMPTY
      read = %i[get head].include?(method)
      # A cache-only read is answered by a store, never the origin: by the
      # SDK's ETag store, or below it, carrying only-if-cached.
      cache_only = read && (CachePolicy.of(options) == CachePolicy::CACHE_ONLY || \
        Http.only_if_cached?(caller_header(options, "Cache-Control")))
      # The probe (README, "Probe on ambiguity") carries no Fresh-After and
      # captures nothing but support.
      probe = Idempotency.probing?
      # README, "Capture": only the API origin's answers are read for
      # tokens, Freshness and support. This stack follows no redirect, so
      # the request's URL is the one that answers.
      on_origin = Security.same_origin?(url, @config.base_url)
      headers = {}

      # README, "Attach": reads on the API origin, unless cache-only or omit.
      # no-cache goes with the tokens unless the SDK sets a Cache-Control of
      # its own (the cache policy's directive); a caller's Fresh-After or
      # Cache-Control replaces the SDK's.
      outgoing = @fresh_after.outgoing \
        if read && !cache_only && !probe && options.freshness != :omit && on_origin
      if outgoing
        headers["Fresh-After"] = outgoing
        headers["Cache-Control"] = "no-cache" unless CachePolicy.directive(method, options)
      end

      # README, "The key": the caller's, sent as given, or one minted here,
      # once per call, outside the retry and 401 replay loops.
      block = method == :post ? KeyedOperations::BLOCKS[operation&.operation] : nil
      key = block ? caller_header(options, "Idempotency-Key") : nil
      minted = !block.nil? && key.nil?
      key = headers["Idempotency-Key"] = Idempotency.mint(now: @idempotency_clock.call) if minted

      Call.new(headers: headers.freeze, key: key, block: block, minted: minted,
        probed: false, probe: probe, capture: !cache_only && on_origin && !probe,
        observe: !cache_only && on_origin, require: read && !probe && options.freshness == :require)
    end

    # A caller header's value, its name matched case-insensitively.
    def caller_header(options, name)
      options&.headers&.find { |key, _| key.casecmp?(name) }&.last
    end

    # The policy a keyed create retries under on this stack: its declared
    # block, its attempts capped by Config#max_retries, with the client's
    # backoff, as Go's doKeyedPost runs it. A call passing retryable: false
    # is sent once, keyed all the same.
    def keyed_policy(block, retryable)
      RetryPolicy.for(retried: retryable != false, cap: @config.max_retries, base_delay: @config.base_delay,
        block: block)
    end

    # What a response says back to the call that sent it, read before
    # anything decodes or maps it, whatever its status: its Fresh-After into
    # the jar, and whether the origin honours Idempotency-Key. No Freshness
    # answer drops a token: tokens leave by expiry, the cap or clear. revalidated: a 2xx an app
    # executor's cache made of a 304, which withdraws no support.
    def settle(call, headers, status, revalidated: false)
      if call&.observe && headers.respond_to?(:each)
        headers = Faraday::Utils::Headers.new.update(headers) unless headers.is_a?(Faraday::Utils::Headers)
        @fresh_after.capture(headers["Fresh-After"]) if call.capture
        @idempotency.observe(status, headers, revalidated: revalidated)
      end
    end

    # A Faraday status error's response settles as any response does; a
    # transport failure has none.
    def settle_failure(call, failure)
      settle(call, failure.response[:headers], failure.response[:status]) \
        if call && failure.respond_to?(:response) && failure.response
    end

    # Freshness mode require: a read that succeeded fails unless the server
    # answered Freshness: fresh. A cache-only read, and one answered off the
    # API origin, always fails (unknown): neither answer is the origin's to
    # confirm. Run once the call's retries are done, so the read is never
    # resent.
    def require_fresh!(call, response)
      if call.require
        freshness = call.capture && on_api_origin?(response) ? response.headers["Freshness"] : nil
        unless freshness == "fresh"
          raise Fizzy::NotConfirmedError.new(freshness: freshness == "stale" ? "stale" : "unknown",
            http_status: call.capture ? response.status : nil)
        end
      end
      response
    end

    # Whether a response answered from the API origin: one with no final URL
    # answered where it was sent, which begin_call already judged.
    def on_api_origin?(response)
      url = response.respond_to?(:url) ? ExecutorResponse.url_or_nil(response.url) : nil
      url.nil? || Security.same_origin?(url, @config.base_url)
    end

    # A 409 answering a keyed create whose first attempt is still running: it
    # is retried like a 503, its Retry-After honoured (README, "Retry"). Any
    # other 409 stays final.
    def in_progress?(error, key)
      !key.nil? && error.http_status == 409 && error.instance_variable_get(:@body_code) == Idempotency::IN_PROGRESS
    end

    # A keyed create's retry decision, read at each one: retry-eligible while
    # the origin honours keys, and then its declared statuses, a lost
    # response, and a 409 in progress.
    def keyed_retry?(error, call, policy, method)
      @idempotency.honoured? && \
        (error.is_a?(Fizzy::NetworkError) || in_progress?(error, call.key) || retry_eligible?(error, policy, method))
    end

    # README, "Probe on ambiguity": a keyed create whose response is lost (a
    # network error once the request may have been sent), while support is
    # unknown, on a client with no app executor, probes once per call, and
    # only when the call could still resend (attempts left under the cap). A
    # status is an answer, never ambiguous, so a 5xx sends no probe. A
    # cancellation (Timeout.timeout, Thread#raise) unwinds past this as no
    # Fizzy::Error, and surfaces at once.
    def probe?(call, error, resendable:)
      resendable && !call.probed && !call.probe && @executor.nil? && !@idempotency_probe.nil? && \
        @idempotency.unknown? && error.is_a?(Fizzy::NetworkError) && !error.instance_variable_get(:@unsent)
    end

    # Sends the probe: one GetMyIdentity through the generated method and this
    # stack, carrying no Fresh-After and none of the call's request options or
    # key. Only what its response says about support counts; its body, status
    # and any failure are discarded.
    def probe_support(call)
      call.probed = true
      begin
        Idempotency.probing { @idempotency_probe.call }
      rescue StandardError
        nil
      end
    end

    # Runs one call, and settles what a keyed create's failure means (README,
    # "Refusals", "The key on other errors"): a 400 idempotency_unsupported
    # refusing the key the SDK minted is sent once more without it
    # (resendable: the body can be sent again), a new request that is never
    # retried; an outcome-unknown refusal is {OutcomeUnknownError}; any other
    # error keeps its type and gains the key, and a network error is not
    # retryable. Yields the call to send.
    def with_idempotency_key(call, resendable: true)
      response, error = begin
        [ yield(call), nil ]
      rescue Fizzy::Error => e
        raise if call.key.nil?

        [ nil, e ]
      end

      if error.nil?
        response
      elsif resendable && unsupported_refusal?(error, call)
        yield call.keyless
      else
        raise keyed_error(error, call.key), cause: error.cause
      end
    end

    # Whether a keyed create's error is the refusal of the key the SDK
    # minted: a 400 idempotency_unsupported. A caller's key fails as any 400.
    def unsupported_refusal?(error, call)
      call.minted && error.http_status == 400 && \
        error.instance_variable_get(:@body_code) == Idempotency::UNSUPPORTED
    end

    # A keyed create's error as the caller sees it: an outcome-unknown
    # refusal as {OutcomeUnknownError}, anything else as itself with the key.
    def keyed_error(error, key)
      code = error.instance_variable_get(:@body_code)
      outcome_unknown = \
        (error.http_status == 409 && [ Idempotency::OUTCOME_UNKNOWN, Idempotency::UNREPLAYABLE ].include?(code)) || \
        (error.http_status == 410 && code == Idempotency::KEY_EXPIRED)
      if outcome_unknown
        Fizzy::OutcomeUnknownError.new(error.message, idempotency_key: key, http_status: error.http_status, \
          hint: error.hint, request_id: error.request_id, retry_after: error.retry_after).tap do |unknown|
          unknown.instance_variable_set(:@executor_response, error.instance_variable_get(:@executor_response))
        end
      else
        error.instance_variable_set(:@idempotency_key, key) if error.idempotency_key.nil?
        # A create's lost response is not safe to resend blind: only under
        # this key, to a server that honours it, which the caller judges.
        error.instance_variable_set(:@retryable, false) if error.is_a?(Fizzy::NetworkError)
        error
      end
    end

    # The Idempotency-Key a default-executor request carries as a keyed
    # create (a POST of an operation {KeyedOperations} lists), or nil.
    def keyed_request_key(request)
      request.method.to_s.casecmp?("POST") && KeyedOperations::BLOCKS.key?(request.operation_id) ? \
        request.header("Idempotency-Key") : nil
    end

    # The statuses that remove a stored entry (basecamp-sdk SPEC §17).
    EVICTING_STATUSES = [ 401, 403, 404, 410 ].freeze

    # Where one GET's entry lives in the store: the URL it is sent to (query
    # included) and the credentials it carries.
    StoreSlot = Data.define(:url, :identity)
    private_constant :StoreSlot

    # A GET through the SDK's ETag store (basecamp-sdk SPEC §13 "Cache Policy
    # and Reactive Reads", §17 "Cache Algorithm"). The store steps aside
    # entirely (no lookup, no validator, nothing stored) for a call carrying
    # caller headers or configure, either of which can change what the
    # response is for. Under cache-only it answers from the store without
    # sending anything, and nothing stored (or a call it steps aside for) is
    # cache_miss. Otherwise the request revalidates: default and network-only
    # alike send the stored validator, a 304 is answered from the store and a
    # 2xx with an ETag is stored (network-only also carries Cache-Control:
    # no-cache, set with the call's options).
    #
    # The SDK's own Fresh-After and Cache-Control (README, "Read-your-writes
    # tokens") are not caller headers: they neither make the store step aside
    # nor enter the identity an entry is stored under.
    def stored_get(url, params:, retried:, request_options:, call: nil)
      aside = request_options && (!request_options.headers.empty? || request_options.configure)
      if CachePolicy.of(request_options) == CachePolicy::CACHE_ONLY
        answer_cache_only(url, params, aside: aside)
      elsif retried
        request_with_retry(:get, url, params: params, request_options: request_options, store: !aside, call: call)
      else
        single_request(:get, url, params: params, body: nil, attempt: 1, request_options: request_options,
          store: !aside, call: call)
      end
    end

    # A cache-only GET answered locally: the stored entry for the URL and the
    # credentials the request would carry, or cache_miss. Nothing is sent, so
    # no request hook fires (as basecamp-sdk's Go store does), and every start
    # the hooks see still has its end.
    def answer_cache_only(url, params, aside:)
      slot = aside ? nil : StoreSlot.new(executor_url(url, params), credential_identity(request_headers))
      entry = slot && @cache.entry(slot.url, identity: slot.identity)
      raise Fizzy::CacheMissError.new, cause: nil unless entry

      stored_response(entry, slot.url)
    end

    # The identity an authenticated GET is stored under: every header the SDK
    # sees on the request when it builds it, by name and value -- its own
    # User-Agent and Accept plus whatever the auth strategy set
    # (Authorization, Cookie, anything else) -- as basecamp-sdk SPEC §17
    # "Cache Key" defines it. None is excluded: a strategy may set or
    # overwrite even Accept or User-Agent. A header added below the SDK (a
    # Faraday middleware or adapter installed through +faraday:+) is not seen
    # here, so is not part of the key, by that contract.
    #
    # Each value is copied and frozen: a strategy that rotates a shared
    # credential String in place while the GET is in flight must not move the
    # response to the new credential's key.
    def credential_identity(headers)
      headers.to_h { |name, value| [ name.to_s.downcase, sent_form(value).dup.freeze ] }
    end

    # Settles a revalidated GET's answer against the store: a 304 to a request
    # that carried the entry's validator is answered from it (the 304's own
    # Link and X-Total-Count win, else the entry's are restored; its final URL
    # likewise), and the merge stored back when it changed anything, only
    # over the entry revalidated (compare-and-set: an entry removed or
    # replaced meanwhile, by a 403 or a newer 200, is not resurrected); a 2xx
    # with an ETag is stored. Returns the stored answer, or nil when the
    # response is the answer.
    #
    # A response from a URL other than the one requested (an app's Faraday
    # middleware or adapter followed a redirect, or moved the request) is not
    # the requested URL's: nothing is stored, no 304 is answered from the
    # store, and the requested URL's entry is dropped, as fizzy's other SDKs
    # keep redirected answers out of the store.
    #
    # A response carrying Freshness: stale (README, "The store rule") is a
    # replica's answer that missed the client's writes: a 2xx is returned but
    # never stored, and the entry already held stays; a 304 still answers
    # from the entry it validated, and stores nothing back.
    def settle_stored(slot, entry, response)
      final_url = response.env&.url&.to_s
      stale = response.headers["Freshness"] == "stale"
      if final_url && final_url != slot.url
        invalidate_entry(slot)
        nil
      elsif response.status == 304 && entry
        merged = entry.merge(
          "etag" => response.headers["ETag"].to_s.empty? ? entry["etag"] : response.headers["ETag"],
          "link" => response.headers["Link"] || entry["link"],
          "total_count" => response.headers["X-Total-Count"] || entry["total_count"],
          "url" => final_url || entry["url"]
        )
        store_entry(slot, merged, over: entry) \
          if !stale && %w[etag link total_count url].any? { |field| merged[field] != entry[field] }
        stored_response(merged, slot.url, answered: response)
      else
        etag = response.headers["ETag"]
        if response.status.between?(200, 299) && etag && !etag.empty? && !stale
          store_entry(slot, { "etag" => etag, "body" => response.body.to_s, "link" => response.headers["Link"],
            "total_count" => response.headers["X-Total-Count"], "url" => final_url })
        end
        nil
      end
    end

    # Best effort, as fizzy's Go client ignores a failed cache write: a store
    # that cannot be written (a read-only directory, a body JSON cannot carry)
    # never fails the GET it would have recorded.
    # over: the entry a 304 revalidated; written only if it is still the
    # stored one.
    def store_entry(slot, entry, over: nil)
      @cache.store(slot.url, etag: entry["etag"], body: entry["body"], identity: slot.identity, link: entry["link"],
        total_count: entry["total_count"], final_url: entry["url"], **(over ? { over: over } : {}))
    rescue SystemCallError, IOError, JSON::GeneratorError, EncodingError
      nil
    end

    # Removes a slot's entry, best effort as store_entry writes.
    def invalidate_entry(slot)
      @cache.invalidate(slot.url, identity: slot.identity)
    rescue SystemCallError, IOError
      nil
    end

    # A stored entry as a 200, with the headers a walk reads, at its final URL.
    # answered: the 304 it answers, whose headers it starts from.
    def stored_response(entry, url, answered: nil)
      headers = Faraday::Utils::Headers.new.update(answered&.headers || {})
      headers.delete("Content-Length")
      headers["Content-Type"] ||= "application/json"
      headers["Link"] ||= entry["link"] if entry["link"]
      headers["X-Total-Count"] ||= entry["total_count"] if entry["total_count"]
      Response.new(body: entry["body"].to_s, status: 200, headers: headers, url: entry["url"] || url)
    end

    # policy: the default executor's {RetryPolicy}, which governs the attempt
    # count and the statuses retried; with none, the client's cap and the
    # error taxonomy (429, 5xx and network failures), as always.
    # One call (one page of a walk) through the app's executor (SPEC §13
    # "Request Executor"): build the request, hand it over once, map what
    # comes back. No auth, no retry, no redirect policy; hooks fire once
    # around the execute, with attempt 1. A keyed create's refused minted
    # key is the one exception: the SDK hands the executor a second request,
    # without the key (README, "Refusals").
    def execute_app(method, url, params: {}, json_body: nil, raw_body: nil, content_type: nil, retryable: nil,
      operation: nil, request_options: nil)
      options = request_options || RequestOptions::EMPTY
      if options.configure
        raise Fizzy::UsageError.new("request_options configure is not available with an app executor", \
          hint: "configure mutates the default executor's Faraday request, which an app executor never builds; " \
                "read the call's request options in the executor instead.")
      elsif !Security.same_origin?(url, @config.base_url)
        # The executor authenticates the API origin: a raw call to another
        # origin would carry the app's credential there.
        raise Fizzy::UsageError.new("an app executor sends only to the configured base URL's origin; " \
          "refusing a request to #{Security.origin(url)}")
      end

      body = if raw_body
        RequestBody.coerce(raw_body).with_content_type(content_type)
      elsif !json_body.nil?
        RequestBody.bytes(::JSON.generate(json_body), content_type: "application/json")
      end

      call = begin_call(method, url, operation: operation, request_options: options)
      response = with_idempotency_key(call, resendable: body.nil? || body.bytes? || body.rereadable?) do |sending|
        execute_app_once(method, url, sending, params: params, body: body, retryable: retryable,
          operation: operation, options: options)
      end
      require_fresh!(call, response)
    end

    # One request through the app's executor, for {#execute_app}.
    def execute_app_once(method, url, call, params:, body:, retryable:, operation:, options:)
      pair = RequestPair.new(@hooks)
      headers = { "User-Agent" => USER_AGENT, "Accept" => "application/json" }
      headers["Content-Type"] = body.content_type if body&.content_type
      # The cache policy's directive, before the caller's headers: a caller
      # Cache-Control, in any case, replaces it (basecamp-sdk SPEC §13 "Cache
      # Policy and Reactive Reads").
      directive = CachePolicy.directive(method, options)
      headers["Cache-Control"] = directive \
        if directive && options.headers.none? { |name, _| name.casecmp?("cache-control") }
      # The call's Fresh-After (and its no-cache) and a minted key, after the
      # SDK's own headers and before the caller's: a caller header replaces
      # the SDK's of the same name in any case, not beside it.
      headers.merge!(call.headers)
      options.headers.each do |name, value|
        headers.delete_if { |key, _| key.casecmp?(name) }
        headers[name] = value
      end
      # A policy reaches the executor on a GET only: any other request is
      # handed default, so a write called with cache-only is sent.
      options = CachePolicy.for_executor(method, options)

      # Idempotent is what the default stack resends: every method but POST,
      # PATCH included, unless the operation says otherwise. A keyed create
      # built while the origin honours keys is idempotent too, and its policy
      # is the operation's declared retry block (README, "Idempotency keys").
      honoured_create = !call.key.nil? && @idempotency.honoured?
      idempotent = retried?(method, retryable) || honoured_create
      request = ExecutorRequest.new(
        operation: operation, operation_id: operation&.operation, method: method.to_s.upcase,
        url: executor_url(url, params), headers: headers.freeze, body: body, idempotent: idempotent,
        retry_policy: RetryPolicy.for(retried: idempotent, cap: @config.max_retries,
          base_delay: @config.base_delay, block: honoured_create ? call.block : nil),
        request_options: options
      )
      info = RequestInfo.new(method: request.method, url: url, attempt: 1)
      pair.start(info)
      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      reply, error = call_executor(request)
      # Read before the reply is mapped, whatever its status (README,
      # "Capture"); a reply that is no response has nothing to read.
      # An answer the executor reports from another origin (a redirect it
      # followed) is neither captured nor read for support.
      if !error && reply.respond_to?(:headers) && reply.headers.is_a?(Hash) && reply.respond_to?(:status) && \
          reply.status.is_a?(Integer) && on_api_origin?(reply)
        # not_modified counts on a GET answered 2xx only, as for the hooks
        # (revalidated?): a write's 2xx withdraws support whatever it says.
        settle(call, reply.headers, reply.status,
          revalidated: request.method == "GET" && reply.status.between?(200, 299) && \
            ExecutorResponse.not_modified?(reply))
      end
      response, error = executor_reply(reply, request) unless error
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      pair.on_request_end(info, RequestResult.new(
        status_code: response&.status || (error.http_status if reply && error.is_a?(Fizzy::Error)),
        duration: duration, error: error,
        retry_after: error.is_a?(Fizzy::Error) ? error.retry_after : nil,
        from_cache: revalidated?(request, response, reply)
      ))
      # Raised as it is: an SDK error keeps the cause it was built with, and
      # the executor's own error the cause it was raised with.
      raise error if error

      response
    rescue Exception => e # rubocop:disable Lint/RescueException -- kept for the end below, then re-raised
      failure = e
      raise
    ensure
      # Ends a started request that has not ended, whatever stopped it. In
      # ensure, not rescue: Thread#kill raises nothing, so only ensure runs
      # (the end then carries no status and no error). Not $!, which inside a
      # caller's own rescue is the caller's exception, not this request's.
      pair&.abandon(failure)
    end

    # The executor's outcome as [reply, error] (SPEC §13 "Responses are
    # mapped as today"). Only the outcomes §13 defines are translated:
    # CacheMiss is cache_miss, and Timeout (or Ruby's own ::Timeout::Error:
    # Net::OpenTimeout, Net::ReadTimeout) a retryable network error. A
    # Fizzy::Error (a wrapped DefaultExecutor's verdict) passes as itself, and
    # so does any other error: the executor's own failures are the app's, so
    # the caller and on_request_end get the instance it raised, not wrapped,
    # copied or re-rendered.
    #
    # Only StandardError is rescued: Ruby's cancellation (Timeout.timeout,
    # Thread#raise of a non-StandardError, Thread#kill) propagates unwrapped.
    def call_executor(request)
      [ @executor.call(request), nil ]
    rescue Executor::CacheMiss => e
      [ nil, Fizzy::CacheMissError.new(cause: e) ]
    rescue Executor::Timeout, ::Timeout::Error => e
      [ nil, Fizzy::NetworkError.new("Request timed out", cause: e) ]
    rescue StandardError => e
      [ nil, e ]
    end

    # Whether an executor's reply is a revalidation the hooks report as
    # from_cache (basecamp-sdk SPEC §13 "Revalidated responses"): its
    # not_modified, read only on a GET answered 2xx. A 304 it hands back is
    # api_error, flag or not, and has no response here.
    def revalidated?(request, response, reply)
      request.method == "GET" && !response.nil? && response.status.between?(200, 299) && \
        ExecutorResponse.not_modified?(reply)
    end

    # An executor's reply as [Response, nil] or [nil, mapped error]. Statuses
    # map as the default stack's do: 4xx and 5xx through the shared mapper (a
    # 504 answering only-if-cached is cache_miss), and a 3xx too, 304
    # included: the SDK follows no redirect and sends no validator of its own,
    # so a 3xx is never the answer an operation decodes.
    def executor_reply(reply, request)
      if !(reply.respond_to?(:status) && reply.respond_to?(:headers) && reply.respond_to?(:body))
        [ nil, Fizzy::UsageError.new("executor must return a Fizzy::ExecutorResponse, got #{reply.class}") ]
      elsif !(reply.status.is_a?(Integer) && reply.status.between?(200, 599))
        # A final response: an informational 1xx, 0 or anything past 599 is
        # no status the SDK can map, and must not read as a success or a 5xx.
        [ nil, Fizzy::UsageError.new("executor returned status #{reply.status.inspect}; " \
          "a final HTTP status from 200 to 599 is expected") ]
      elsif !(reply.headers.nil? || reply.headers.is_a?(Hash))
        [ nil, Fizzy::UsageError.new("executor returned headers as a #{reply.headers.class}; a Hash is expected") ]
      else
        headers = Faraday::Utils::Headers.new.update(reply.headers || {})
        body = reply.body.to_s
        final_url = reply.respond_to?(:url) ? ExecutorResponse.url_or_nil(reply.url) : nil
        if reply.status >= 400
          cache_only = Http.only_if_cached?(request.header("Cache-Control"))
          [ nil, map_status(reply.status, body, headers, refresh_on_401: false, cache_only: cache_only) ]
        elsif reply.status >= 300
          [ nil, status_3xx_error(reply.status, body, headers, final_url || request.url) ]
        else
          [ Response.new(body: body, status: reply.status, headers: headers, url: final_url), nil ]
        end
      end
    end

    # A 3xx answering an API request through an app executor, as its error. A
    # redirect's message names the Location's origin only, never the whole
    # Location, whose path or query may be signed; a 304 maps as any other
    # status.
    def status_3xx_error(status, body, headers, url)
      if status == 304
        map_status(status, body, headers, refresh_on_401: false)
      else
        origin = Http.location_origin(headers["Location"], url)
        target = origin ? " to #{origin}" : ""
        err = Fizzy::APIError.from_status(status, "Redirect (HTTP #{status})#{target} not followed")
        request_id = headers["X-Request-Id"]
        err.instance_variable_set(:@request_id, request_id) if request_id
        err
      end
    end

    # The absolute URL Faraday would send for url and params: the same query
    # encoding (and order) the default stack puts on the wire.
    def executor_url(url, params)
      request = @faraday.build_request(:get) do |req|
        req.url(url)
        req.params.update(params) if params&.any?
      end
      @faraday.build_exclusive_url(request.path, request.params, request.options.params_encoder).to_s
    end

    # raw_body: the default executor's streamed RequestBody, sent through
    # single_request_raw, which opens it afresh on each attempt.
    #
    # call: the call's state from {#begin_call}, whose headers ride every
    # attempt and which every response settles; a keyed call's attempts are
    # judged by {#keyed_retry?}, after the probe {#probe?} allows. key: the
    # Idempotency-Key the request carries, whose 409 in progress is retried;
    # defaults to the call's (DefaultExecutor passes the one its request
    # carries, built retry-eligible).
    def request_with_retry(method, url, params: {}, body: nil, raw_body: nil, request_options: nil, base_headers: nil,
      policy: nil, skip_auth: false, store: false, call: nil, key: call&.key)
      # max_retries counts total attempts and is floored at one: whether a
      # request reaches the wire at all must not depend on the retry budget.
      max_attempts = [ policy ? policy.max_attempts : @config.max_retries, 1 ].max
      attempt = 0
      last_error = nil

      loop do
        attempt += 1
        break if attempt > max_attempts

        begin
          return raw_body ? \
            single_request_raw(method, url, body: raw_body, content_type: nil, attempt: attempt, \
              request_options: request_options, base_headers: base_headers, skip_auth: skip_auth) : \
            single_request(method, url, params: params, body: body, attempt: attempt, request_options: request_options,
              base_headers: base_headers, skip_auth: skip_auth, store: store, call: call)
        rescue Fizzy::RateLimitError, Fizzy::NetworkError, Fizzy::APIError => e
          eligible = if call&.key
            # A keyed create's own failure: probe once when its response is
            # lost and support unknown, then judge it by what the client
            # knows now.
            probe_support(call) if probe?(call, e, resendable: attempt < max_attempts)
            keyed_retry?(e, call, policy, method)
          else
            retry_eligible?(e, policy, method) || in_progress?(e, key)
          end
          raise e unless eligible

          last_error = e

          # Don't sleep if this was the last attempt
          break if attempt >= max_attempts

          delay = calculate_delay(attempt, e.retry_after, policy)

          @hooks.on_retry(
            RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt),
            attempt + 1, e, delay
          )
          sleep(delay)
        end
      end

      noun = max_attempts == 1 ? "attempt" : "attempts"
      raise last_error || Fizzy::APIError.new("Request failed after #{max_attempts} #{noun}")
    end

    # A status a policy names is retried, attempts permitting; a status-less
    # failure (the network) by the taxonomy. A cache-only miss never is. A
    # redirect answering a write (any method but GET or HEAD; see
    # #write_redirect_error) never is either, whatever the policy lists: its
    # 3xx is the answer, returned or raised as it is.
    def retry_eligible?(error, policy, method)
      if REDIRECT_STATUSES.include?(error.http_status) && !REDIRECT_READ_METHODS.include?(method.to_s.downcase.to_sym)
        false
      elsif policy && error.http_status
        policy.retry_on.include?(error.http_status)
      else
        error.retryable?
      end
    end

    # base_headers: the default executor's request headers, sent as given
    # (the caller's headers already among them), with only the credential
    # added here. skip_auth: the request's own Cookie is that credential, and
    # a 401 refreshes nothing.
    #
    # store: this GET goes through the SDK's ETag store (#stored_get), keyed
    # per attempt on the credentials the SDK builds it with, so the replay after a
    # refreshed 401 is looked up and stored under the identity it carries.
    #
    # call: the call's state ({#begin_call}): its headers go after the SDK's
    # own (and after the store's identity is taken) and before the caller's,
    # and every response settles into it (README, "Read-your-writes tokens",
    # "Idempotency keys"). Under DefaultExecutor there is none: the request's
    # headers are already complete, and the client above the executor
    # settles what it returns.
    def single_request(method, url, params:, body:, attempt:, retry_count: 0, request_options: nil, base_headers: nil,
      skip_auth: false, store: false, call: nil)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      pair = RequestPair.new(@hooks)
      pair.start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      cache_only = false
      result = begin
        headers = authenticated_headers(info, start_time, pair: pair, json_body: !body.nil?, base_headers: base_headers,
          skip_auth: skip_auth)
        if store
          slot = StoreSlot.new(executor_url(url, params), credential_identity(headers))
          entry = @cache.entry(slot.url, identity: slot.identity)
          headers["If-None-Match"] = entry["etag"] if entry
        end
        headers.merge!(call.headers) if call && base_headers.nil?
        response = @faraday.run_request(method, url, body, headers) do |req|
          req.params.merge!(params) if params.any?
          apply_request_options(req, request_options, merge_headers: base_headers.nil?)
          cache_only = Http.only_if_cached?(req.headers["Cache-Control"])
        end

        settle(call, response.headers, response.status)
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url) || write_redirect_error(method, response, url)
        answered = settle_stored(slot, entry, response) if slot && !refusal
        result = RequestResult.new(status_code: answered ? answered.status : response.status, duration: duration,
          error: refusal, from_cache: !answered.nil?)
        pair.on_request_end(info, result)
        raise refusal if refusal

        answered || Response.new(
          body: response.body,
          status: response.status,
          headers: response.headers,
          url: response.env&.url&.to_s
        )
      rescue Faraday::Error => e
        # Only kept: see faraday_failure.
        failure = e
      rescue ConfigureRefused => e
        refused(e.error, info: info, start_time: start_time, pair: pair)
      end

      if failure.nil?
        result
      else
        settle_failure(call, failure)
        # An entry is removed on 401, 403, 404 and 410 (basecamp-sdk SPEC §17).
        invalidate_entry(slot) if slot && EVICTING_STATUSES.include?(failure.response&.dig(:status))
        error = faraday_failure(failure, info: info, start_time: start_time, pair: pair, cache_only: cache_only,
          refresh_on_401: !skip_auth)
        # After a successful token refresh on 401, retry the request once
        if retry_count < 1 && replay_after_refresh?(error)
          single_request(method, url, params: params, body: body, attempt: attempt, retry_count: retry_count + 1,
            request_options: request_options, base_headers: base_headers, skip_auth: skip_auth, store: store,
            call: call)
        else
          raise error, cause: error.cause
        end
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- kept for the end below, then re-raised
      abandoned = e
      raise
    ensure
      # Ends this attempt if nothing above did: a cancellation (Thread#kill,
      # which raises nothing and runs only ensure; Timeout.timeout) or an
      # error no rescue above maps. The end then carries that exception, or
      # nothing for a kill. A no-op once the attempt has ended.
      pair&.abandon(abandoned)
    end

    # request_headers, with a failure to build them (the SDK's refusal of a
    # value, a token provider's own error) reported to on_request_end, so the
    # request's start is paired with its end. Re-raised as it was. A Faraday
    # error (a provider fetching its token over Faraday) is left to the
    # caller's rescue, which maps, scrubs and reports it as it maps any
    # transport failure of the request.
    def authenticated_headers(info, start_time, pair:, json_body: false, base_headers: nil, skip_auth: false)
      base_headers ? callers_over_auth(base_headers.to_h, skip_auth: skip_auth) : request_headers(json_body: json_body)
    rescue Faraday::Error
      raise
    rescue StandardError => e
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      pair.on_request_end(info, RequestResult.new(duration: duration, error: e))
      raise
    end

    # The default executor's request headers, authenticated, with the
    # request's own headers set back over what the auth strategy wrote (SPEC
    # §13 "Order on each request": the caller's headers replace a same-named
    # one the auth strategy set). Names are matched case-insensitively and the
    # strategy's spelling dropped, so one value is sent. Run per attempt, so
    # every retry and the replay after a refreshed 401 carry it. The
    # credentials (Authorization, Cookie) stay the strategy's, and transport
    # headers the stack's. Accept, User-Agent and Content-Type describe the
    # request, and its headers are the whole set of them, so a value the
    # strategy wrote for one the request does not carry (a Content-Type on a
    # request without a body) is dropped too.
    #
    # skip_auth: the client's strategy is not run. The request's own Cookie
    # (MagicLinkFlow's pending cookie, or none) is set in its place, checked
    # as a strategy's credential is, and any Authorization it carries dropped.
    def callers_over_auth(base_headers, skip_auth: false)
      headers = skip_auth ? \
        authenticate(base_headers.reject { |key, _| CREDENTIAL_HEADERS.include?(key.to_s.downcase) }, \
          RequestCookie.new(base_headers)) : \
        authenticate(base_headers.dup)
      headers.delete_if { |key, _| DESCRIPTIVE_HEADERS.include?(key.to_s.downcase) }
      base_headers.each do |name, value|
        unless CREDENTIAL_HEADERS.include?(name.to_s.downcase) || \
            RequestOptions::TRANSPORT_HEADERS.include?(name.to_s.downcase)
          headers.delete_if { |key, _| key.to_s.casecmp?(name.to_s) }
          headers[name] = value
        end
      end
      headers
    end

    # The owned headers that carry credentials: the auth strategy's to set.
    CREDENTIAL_HEADERS = %w[authorization cookie].freeze

    # Stands in for the auth strategy on a skip_auth request: sets the
    # request's own Cookie, when it carries one, and nothing else.
    # @api private
    class RequestCookie
      include AuthStrategy

      def initialize(headers)
        @cookie = headers.find { |key, _| key.to_s.casecmp?("cookie") }&.last
      end

      def authenticate(headers)
        headers["Cookie"] = @cookie if @cookie
      end
    end

    # The owned headers that describe the request: the executor request's.
    DESCRIPTIVE_HEADERS = (RequestOptions::OWNED_HEADERS - CREDENTIAL_HEADERS).freeze

    # json_body: a JSON request body's Content-Type is named here rather than
    # left to Faraday's :json middleware, which would add the same value later,
    # inside the stack -- so a request_options configure hook, which runs before
    # the stack, sees every header the SDK owns. The wire is unchanged.
    def request_headers(json_body: false)
      headers = {
        "User-Agent" => USER_AGENT,
        "Accept" => "application/json"
      }
      headers["Content-Type"] = "application/json" if json_body
      authenticate(headers)
    end

    # Runs the auth strategy on a request's headers: the SDK's own, or the
    # default executor's request headers, which carry everything but the
    # credential.
    def authenticate(headers, strategy = @auth_strategy)
      # Each value copied too: a strategy may append to a value in place.
      before = headers.transform_values { |value| value.dup }
      strategy.authenticate(headers)
      # Net::HTTP refuses a header value carrying CR or LF with an ArgumentError
      # that quotes the whole value, and sends a NUL as it is; a credential is
      # exactly what a strategy sets. So a value the strategy added or changed
      # that carries CR, LF or NUL is refused here first, as an auth error that
      # names no value, keeps no cause and has no status: nothing was sent, so
      # there is no 401 to refresh on.
      # An array is judged as Faraday sends it, joined.
      if headers.any? { |name, value| before[name] != value && sent_form(value).b.match?(UNSENDABLE_VALUE) }
        # cause: nil, or a refusal raised while the caller rescues something
        # would take that as Ruby's own cause.
        raise Fizzy::AuthError.new("auth strategy set a header that is not a valid header value", \
          hint: "Check the access token or session value for a stray control character", http_status: nil), cause: nil
      end

      headers
    end

    # A header value as Faraday writes it: an array joined with ", ".
    def sent_form(value)
      value.respond_to?(:to_ary) ? value.to_ary.join(", ") : value.to_s
    end

    # What request_headers refuses in a value the auth strategy set.
    UNSENDABLE_VALUE = /[\r\n\0]/n

    # A RequestBody is read as it is sent (streamed_payload); a String or an
    # IO goes to Faraday as it always has.
    # call: as {#single_request}'s.
    def single_request_raw(method, url, body:, content_type:, attempt:, request_options: nil, base_headers: nil,
      skip_auth: false, call: nil)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      pair = RequestPair.new(@hooks)
      pair.start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      stream = nil
      cache_only = false
      result = begin
        headers = authenticated_headers(info, start_time, pair: pair, base_headers: base_headers, skip_auth: skip_auth)
        headers["Content-Type"] = content_type || (body.content_type if body.is_a?(RequestBody)) if base_headers.nil?
        headers.merge!(call.headers) if call && base_headers.nil?
        payload = body
        payload, stream = streamed_payload(body, headers) if body.is_a?(RequestBody)
        response = @faraday.run_request(method, url, payload, headers) do |req|
          apply_request_options(req, request_options, merge_headers: base_headers.nil?)
          cache_only = Http.only_if_cached?(req.headers["Cache-Control"])
        end

        settle(call, response.headers, response.status)

        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url) || write_redirect_error(method, response, url)
        result = RequestResult.new(status_code: response.status, duration: duration, error: refusal)
        pair.on_request_end(info, result)
        raise refusal if refusal

        Response.new(
          body: response.body,
          status: response.status,
          headers: response.headers,
          url: response.env&.url&.to_s
        )
      rescue Faraday::Error => e
        # Only kept: see faraday_failure.
        failure = e
      rescue ConfigureRefused => e
        refused(e.error, info: info, start_time: start_time, pair: pair)
      ensure
        # A stream factory may hand back anything that reads; close it when it can.
        stream.close if stream.respond_to?(:close)
      end

      if failure.nil?
        result
      else
        settle_failure(call, failure)
        error = faraday_failure(failure, info: info, start_time: start_time, pair: pair, cache_only: cache_only,
          refresh_on_401: !skip_auth)
        raise error, cause: error.cause
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- kept for the end below, then re-raised
      abandoned = e
      raise
    ensure
      # As in single_request: an attempt nothing above ended ends here.
      pair&.abandon(abandoned)
    end

    # A RequestBody as Faraday's payload for one attempt: bytes as a String
    # (unless progress is wanted), anything else as a freshly opened stream,
    # which Net::HTTP sends as body_stream. Net::HTTP refuses a body_stream
    # with neither Content-Length nor chunked framing, so the SDK sets one:
    # these are the transport's own framing headers, never a caller's.
    # Returns [payload, stream-to-close-or-nil].
    def streamed_payload(body, headers)
      if body.bytes? && body.on_progress.nil?
        [ body.data, nil ]
      else
        io = body.open
        reader = body.on_progress ? RequestBody::ProgressReader.new(io, total: body.length, on_progress: body.on_progress) : io
        if body.length
          headers["Content-Length"] = body.length.to_s
        else
          headers["Transfer-Encoding"] = "chunked"
        end
        [ reader, body.close_after_send? ? io : nil ]
      end
    end

    # Carries a configure refusal out of Faraday's request block, which is the
    # only way to stop run_request before it sends. A class of its own, so the
    # rescue that reports it cannot catch anything else: the off-origin
    # redirect refusal, a UsageError raised after on_request_end already fired,
    # passes it by.
    class ConfigureRefused < StandardError
      attr_reader :error

      def initialize(error)
        @error = error
        super(error.message)
      end
    end
    private_constant :ConfigureRefused

    # A request refused before it was sent (configure moved its origin or
    # method): it started, so the hooks see it end, with the refusal. Raised
    # with no cause, which would otherwise be the internal ConfigureRefused.
    def refused(error, info:, start_time:, pair:)
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      pair.on_request_end(info, RequestResult.new(duration: duration, error: error))
      raise error, cause: nil
    end

    # The SDK has built the request (owned headers included); then the caller's
    # headers are set -- replacing a same-named header the SDK did not own;
    # Faraday's header map compares names case-insensitively -- then the
    # options ride into the Faraday request context, where the caller's
    # adapter or middleware reads them, then configure runs. A fresh context
    # hash, never a mutation of the existing one: Faraday copies the
    # connection's request options shallowly, so an in-place merge would leak
    # one call's options into the next. Nil or empty options leave the request
    # exactly as it was. Runs on every attempt and every page.
    # merge_headers: false for the default executor, whose request headers
    # already carry the caller's.
    #
    # The cache policy's directive (basecamp-sdk SPEC §13 "Cache Policy and
    # Reactive Reads") is set before the caller's headers, so a caller
    # Cache-Control replaces it. Not for the default executor, whose request
    # headers are the complete set (an app executor's client set it there).
    def apply_request_options(req, request_options, merge_headers: true)
      unless request_options.nil? || request_options.empty?
        directive = CachePolicy.directive(req.http_method, request_options) if merge_headers
        req.headers["Cache-Control"] = directive if directive
        req.headers.merge!(request_options.headers) if merge_headers
        req.options.context = (req.options.context || {}).merge(RequestOptions::CONTEXT_KEY => request_options)
        configure_within_origin(req, request_options.configure) if request_options.configure
      end
    end

    # configure may change anything on the request but where it goes and its
    # method: the origin it resolves to against the connection's url_prefix
    # (req.path may be relative to it) is taken before and after, and a move --
    # or a path that no longer resolves -- is refused before the request enters
    # the stack, so nothing is sent. The method is fixed because retry
    # eligibility was decided for it: a GET's retries applied to a write would
    # repeat the write whenever a response was lost.
    def configure_within_origin(req, configure)
      before = request_origin(req)
      method = req.http_method
      configure.call(req)
      after = request_origin(req)
      if after.nil? || after != before
        raise ConfigureRefused.new(Fizzy::UsageError.new("request_options configure changed the request origin", \
          hint: "configure may change anything on the request except its scheme, host, port and method."))
      elsif req.http_method != method
        raise ConfigureRefused.new(Fizzy::UsageError.new("request_options configure may not change the request's method"))
      end
    end

    def request_origin(req)
      uri = @faraday.build_exclusive_url(req.path)
      uri.host.nil? ? nil : [ uri.scheme&.downcase, uri.host.downcase, uri.port ]
    rescue URI::Error, ArgumentError, TypeError
      nil
    end

    # Faraday's default stack follows no redirect, so a 3xx comes back as the answer. One
    # whose Location leaves the API origin is refused, as every other SDK refuses it,
    # rather than read as an empty success: Fizzy's API never redirects off its origin.
    # The error names only the target's origin, since a redirect's path and query can
    # be signed.
    # The UsageError for a redirect whose Location leaves the API origin, or nil.
    # Returned rather than raised, so on_request_end sees it as it sees any error.
    #
    # A request sent to a localhost URL (which only {#default_executor_url!} lets
    # off the base URL's origin) is held to that URL's own origin instead: the
    # executor conformance suite serves its cases from 127.0.0.1 to an app's
    # DefaultExecutor configured for the real API. Every hop is compared with the
    # request's starting localhost origin, never the base URL's, so a loopback
    # request redirected to the API origin (directly, or after hops a wrapper
    # followed on loopback, each sent as its own request from that origin) is
    # refused. That latitude is localhost's alone, and never reaches a request
    # sent to the API's own origin.
    def off_origin_redirect_refusal(response, url)
      location = response.headers["location"].to_s
      target = Security.resolve_url(url, location) if REDIRECT_STATUSES.include?(response.status) && !location.empty?
      allowed = Security.localhost?(url) ? url : @config.base_url
      on_origin = target && Security.same_origin?(target, allowed)
      if target && !on_origin
        Fizzy::UsageError.new("Redirect off the Fizzy origin to #{Security.origin(target)} refused")
      elsif target && Security.userinfo?(target)
        Fizzy::UsageError.new("Redirect to a URL carrying credentials refused")
      end
    end

    # The methods whose redirect is the request's answer to read, never a write
    # to resend: everything else is a write.
    REDIRECT_READ_METHODS = %i[get head].freeze
    private_constant :REDIRECT_READ_METHODS

    # basecamp-sdk SPEC §13 "Redirect Handling", rule 4 of "Request Executor":
    # a redirect answering a write (any method but GET or HEAD) is never
    # followed, on any origin. Following it is a different write (a 307 or 308
    # resends the body to another resource) or a bodiless GET whose 2xx reads
    # as the write's success (a 301, 302 or 303). Faraday follows nothing, so
    # what this stops is the 3xx reading as an empty success: it is the call's
    # api_error, carrying the status and X-Request-Id, and never retried (no
    # retry policy names a 3xx). Checked after the off-origin and userinfo
    # refusals, which stay usage errors for every method. Carries the response
    # for DefaultExecutor, which hands the 3xx back as the answer, with the URL
    # Faraday sent it to, as every other response it returns carries.
    # The APIError, or nil.
    def write_redirect_error(method, response, url)
      if REDIRECT_STATUSES.include?(response.status) && !REDIRECT_READ_METHODS.include?(method.to_s.downcase.to_sym)
        body = Fizzy.body_text(response.body)
        status_3xx_error(response.status, body, response.headers, url).tap do |err|
          err.instance_variable_set(:@executor_response, \
            ExecutorResponse.new(status: response.status, headers: response.headers, body: body,
              url: response.env&.url&.to_s))
        end
      end
    end

    # The Faraday error a request ended in, as the SDK error the caller raises,
    # with the request's end reported to the hooks: a status error through
    # handle_error, anything else as a transport failure.
    #
    # Called after the rescue that caught the Faraday error, never inside it,
    # and the caller raises with cause: error.cause. A Faraday error holds the
    # request it failed on, Authorization or Cookie header and body included,
    # and anything raised inside that rescue would take it as Ruby's own
    # cause: the mapped error, a token provider's error from the refresh a 401
    # runs, anything the replay after that refresh raises.
    def faraday_failure(exception, info:, start_time:, pair:, cache_only: false, refresh_on_401: true)
      # Faraday::TimeoutError < Faraday::ServerError: named first, or a
      # stalled read classifies as a status-less api_error.
      if exception.is_a?(Faraday::TimeoutError) || \
          !(exception.is_a?(Faraday::ServerError) || exception.is_a?(Faraday::ClientError))
        transport_failure(exception, info: info, start_time: start_time, pair: pair)
      else
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        error = handle_error(exception, cache_only: cache_only, refresh_on_401: refresh_on_401)
        pair.on_request_end(info, RequestResult.new(
          status_code: exception.response&.dig(:status),
          duration: duration,
          error: error,
          retry_after: error.respond_to?(:retry_after) ? error.retry_after : nil
        ))
        error
      end
    end

    # Whether a 401 is sent again, once, with the refreshed token: only when
    # map_status refreshed the token for this very error. The flag rides the
    # error, not this object, so concurrent requests on one executor (a
    # skip_auth 401 among them) never read or spend another request's refresh.
    def replay_after_refresh?(error)
      error.is_a?(Fizzy::AuthError) && error.http_status == 401 && \
        error.instance_variable_get(:@token_refreshed) == true
    end

    # A transport failure — no HTTP response, so no status to map — as the
    # network error the caller and on_request_end both see: a timeout by name,
    # anything else as a connection failure, both retryable. Its cause is the
    # Faraday error's scrubbed stand-in ({Error.scrubbed_cause}).
    def transport_failure(exception, info:, start_time:, pair:)
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      message = exception.is_a?(Faraday::TimeoutError) ? "Request timed out" : "Connection failed"
      error = Fizzy::NetworkError.new(message, cause: exception)
      # Read here, where the Faraday error still wraps the adapter's: a
      # request that never left fails unambiguously (README, "Probe on
      # ambiguity"). The scrubbed cause keeps no wrapped exception.
      error.instance_variable_set(:@unsent, Idempotency.unsent?(exception))
      pair.on_request_end(info, RequestResult.new(duration: duration, error: error))
      error
    end

    # cache_only: the request carried Cache-Control: only-if-cached.
    def handle_error(error, cache_only: false, refresh_on_401: true)
      status = error.response&.dig(:status)
      body = error.response&.dig(:body)
      headers = error.response&.dig(:headers) || {}

      err = map_status(status, body, headers, refresh_on_401: refresh_on_401, cache_only: cache_only)
      # Kept for DefaultExecutor, which hands the final response back as a
      # response rather than an error. Status, headers and body only: the
      # Faraday error's request carries the credential.
      if status
        err.instance_variable_set(:@executor_response, \
          ExecutorResponse.new(status: status, headers: headers, body: Fizzy.body_text(body)))
      end
      err
    end

    # The status mapper behind both executors. cache_only: the request
    # carried Cache-Control: only-if-cached, so a 504 is the cache's "nothing
    # stored" (RFC 9111 §5.2.1.7), not a gateway failure, and is never retried.
    # refresh_on_401: false under an app executor, which owns its credential.
    def map_status(status, body, headers, refresh_on_401: true, cache_only: false)
      retry_after = parse_retry_after(headers["Retry-After"] || headers["retry-after"])
      request_id = headers["X-Request-Id"] || headers["x-request-id"]

      err = case status
      when 401
        # Try token refresh; the error carries whether it did, for its own
        # request's replay alone (replay_after_refresh?).
        refreshed = refresh_on_401 && @token_provider&.refreshable? && @token_provider.refresh
        Fizzy::AuthError.new("Authentication failed").tap do |auth_error|
          auth_error.instance_variable_set(:@token_refreshed, true) if refreshed
        end
      when 403
        Fizzy::ForbiddenError.new("Access denied")
      when 404
        Fizzy::NotFoundError.new("Resource", "unknown")
      when 429
        Fizzy::RateLimitError.new(retry_after: retry_after)
      when 400
        message = Security.truncate(Fizzy.parse_error_message(body) || "Validation failed")
        Fizzy::ValidationError.new(message, http_status: status)
      when 422
        Fizzy.validation_error(body)
      when 500
        Fizzy::APIError.new("Server error (500)", http_status: 500, retryable: true)
      when ->(code) { code == 504 && cache_only }
        Fizzy::CacheMissError.new(http_status: 504)
      when 502, 503, 504
        Fizzy::APIError.new("Gateway error (#{status})", http_status: status, retryable: true)
      else
        message = Security.truncate(Fizzy.parse_error_message(body) || "Request failed (HTTP #{status})")
        Fizzy::APIError.from_status(status || 0, message)
      end

      err.instance_variable_set(:@request_id, request_id) if request_id
      # The body's top-level code, which a keyed create's refusals are read
      # by (README, "Refusals"). A 409 idempotency_in_progress is retried
      # like a 503, so it carries its Retry-After as a 429 does.
      body_code = Idempotency.error_code(body)
      err.instance_variable_set(:@body_code, body_code)
      err.instance_variable_set(:@retry_after, retry_after) \
        if status == 409 && body_code == Idempotency::IN_PROGRESS && err.retry_after.nil?
      err
    end

    # Where a request goes. Every request this stack sends carries the client's
    # credential (the bearer token or the session cookie), so an absolute URL
    # is taken only on the configured base URL's origin; anything else is
    # refused as a usage error before a request is built, as Rust's client
    # refuses it. Nor may it carry userinfo. Plain http stays refused off
    # localhost and the config's development_http_hosts; neither is excused
    # from the origin check. No message echoes the URL, whose path or query
    # may be signed: only its origin.
    # @raise [UsageError] for an absolute URL off the base URL's origin
    def build_url(path)
      if path.match?(%r{\Ahttps?://}i)
        if !path.match?(%r{\Ahttps://}i) && !permits_cleartext?(path)
          raise Fizzy::UsageError.new("URL must use HTTPS: #{Security.origin(path)}")
        elsif !Security.same_origin?(path, @config.base_url)
          raise Fizzy::UsageError.new("URL is not on the configured base URL's origin; " \
            "refusing to send this client's credentials to #{Security.origin(path)}")
        elsif Security.userinfo?(path)
          raise Fizzy::UsageError.new("URL carries credentials of its own; refused")
        end

        path
      else
        path = "/#{path}" unless path.start_with?("/")
        "#{@config.base_url}#{path}"
      end
    end

    def calculate_delay(attempt, server_retry_after, policy = nil)
      return server_retry_after if server_retry_after&.positive?

      # Exponential backoff: base_delay * 2^(attempt-1) + jitter
      base_delay = policy ? policy.base_delay_ms / 1000.0 : @config.base_delay
      base = base_delay * (2**(attempt - 1))
      jitter = rand * @config.max_jitter
      base + jitter
    end

    def parse_retry_after(value)
      return nil if value.nil? || value.empty?

      # Try parsing as seconds (integer)
      seconds = Integer(value, exception: false)
      return seconds if seconds&.positive?

      # Try parsing as HTTP-date
      begin
        date = Time.httpdate(value)
        diff = (date - Time.now).to_i
        return diff if diff.positive?
      rescue ArgumentError
        # Not a valid HTTP-date
      end

      nil
    end

    def parse_next_link(link_header)
      return nil if link_header.nil? || link_header.empty?

      link_header.split(",").each do |part|
        part = part.strip
        next unless part.include?('rel="next"')

        start = part.index("<")
        finish = part.index(">", start || 0)
        return part[(start + 1)...finish] if start && finish
      end

      nil
    end
  end

  # Wraps an HTTP response.
  class Response
    # @return [String] response body
    attr_reader :body

    # @return [Integer] HTTP status code
    attr_reader :status

    # @return [Hash] response headers
    attr_reader :headers

    # @return [String, nil] the URL that answered: where the default stack
    #   sent the request (after a request_options +configure+ or a transport
    #   middleware rewrote it), or where an app executor reports it ended up.
    #   Pagination resolves a relative Link against it.
    attr_reader :url

    def initialize(body:, status:, headers:, url: nil)
      @body = body
      @status = status
      @headers = headers
      @url = url
    end

    # Parses the response body as JSON.
    # @return [Hash, Array]
    def json
      @json ||= begin
        Security.check_body_size!(@body, Security::MAX_RESPONSE_BODY_BYTES)
        JSON.parse(@body)
      end
    end

    # Returns whether the response was successful (2xx).
    # @return [Boolean]
    def success?
      status >= 200 && status < 300
    end
  end
end
