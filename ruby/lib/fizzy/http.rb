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

    # @param config [Config] configuration settings
    # @param token_provider [TokenProvider, nil] token provider (deprecated, use auth_strategy)
    # @param auth_strategy [AuthStrategy, nil] authentication strategy
    # @param hooks [Hooks] observability hooks
    # @param faraday [#call, nil] called with the API Faraday::Connection as it
    #   is built, after the SDK's own middleware and adapter: the app's
    #   transport seam (middleware, an adapter), which reads each call's
    #   {RequestOptions} from +env.request.context[RequestOptions::CONTEXT_KEY]+
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil)
      raise ArgumentError, "faraday must respond to #call" unless faraday.nil? || faraday.respond_to?(:call)

      @config = config
      @configure_faraday = faraday
      @auth_strategy = auth_strategy || BearerAuth.new(token_provider)
      @token_provider = token_provider || (@auth_strategy.is_a?(BearerAuth) ? @auth_strategy.token_provider : nil)
      @hooks = hooks || NoopHooks.new
      @faraday = build_faraday_client
    end

    # @return [String] the configured base URL
    def base_url
      @config.base_url
    end

    # Performs a GET request.
    # @param path [String] URL path
    # @param params [Hash] query parameters
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def get(path, params: {}, request_options: nil)
      request(:get, path, params: params, request_options: request_options)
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
    def post(path, body: nil, retryable: nil, request_options: nil)
      request(:post, path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a PUT request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def put(path, body: nil, retryable: nil, request_options: nil)
      request(:put, path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a PATCH request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def patch(path, body: nil, retryable: nil, request_options: nil)
      request(:patch, path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a DELETE request.
    # @param path [String] URL path
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def delete(path, retryable: nil, request_options: nil)
      request(:delete, path, retryable: retryable, request_options: request_options)
    end

    # Performs a POST request with raw binary data.
    # Used for file uploads.
    # @param path [String] URL path
    # @param body [String, IO] raw binary data
    # @param content_type [String] MIME content type
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post_raw(path, body:, content_type:, request_options: nil)
      RequestOptions.check!(request_options)
      url = build_url(path)
      single_request_raw(:post, url, body: body, content_type: content_type, attempt: 1, request_options: request_options)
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
    def paginate(path, params: {}, request_options: nil, &block)
      # Checked at the call, before the lazy return: a stray Hash is refused
      # where it was passed, not when the Enumerator is first iterated.
      RequestOptions.check!(request_options)
      return to_enum(:paginate, path, params: params, request_options: request_options) unless block

      url = build_url(path)
      page = 1
      @hooks.on_paginate(url, page)
      response, items = fetch_page(url, params: params, page: page, request_options: request_options)

      loop do
        items.each(&block)

        next_url = next_page_url(response, url)
        break if next_url.nil? || page >= @config.max_pages

        page += 1
        @hooks.on_paginate(next_url, page)
        response, items = fetch_page(next_url, params: {}, page: page, request_options: request_options)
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
    def read_page(path, params: {}, continuation: nil, request_options: nil)
      RequestOptions.check!(request_options)
      first_url = build_url(first_page_path!(path))

      if continuation.nil? || continuation == ""
        url = first_url
        response, items = fetch_page(url, params: params, page: 1, request_options: request_options)
      else
        url = validate_continuation!(continuation, first_url: first_url)
        response, items = fetch_page(url, params: {}, page: "continued", request_options: request_options)
      end

      Page.new(items: items, next_continuation: next_page_url(response, url),
        total_count: parse_total_count(response.headers))
    end

    private

    # One page's GET (with the GET retry policy) and its parse, shared by the
    # walk and the page read: both send page 1 as build_url(path) with +params+
    # and every later page as a bare GET to its URL.
    # @return [Array(Response, Object)] response, parsed items
    def fetch_page(url, params:, page:, request_options: nil)
      response = get(url, params: params, request_options: request_options)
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
    # answered ({Response#url}: where the request went once configure or a
    # transport middleware rewrote it; +request_url+ when it reports none), or
    # nil when there is none. Shared by the walk (before following it) and the
    # page read (before handing it out). The origin is checked against
    # +request_url+, the URL this SDK asked for, never the answered one, so a
    # transport that moved the request cannot carry the walk off the origin.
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
    # an absolute https URL (or http on localhost, as {#build_url} allows) on the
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
        f.request :json
        f.response :raise_error
        f.adapter Faraday.default_adapter
        # The app's hook runs last, so a middleware it adds sits inside the
        # SDK's (after :json encoding and the owned headers, before the
        # adapter) and sees the final request and env.request.context; an
        # f.adapter call here replaces the default one set above.
        @configure_faraday&.call(f)
      end
    end

    def request(method, path, params: {}, body: nil, retryable: nil, request_options: nil)
      RequestOptions.check!(request_options)
      url = build_url(path)
      should_retry = retryable.nil? ? (method != :post) : retryable

      if should_retry
        request_with_retry(method, url, params: params, body: body, request_options: request_options)
      else
        single_request(method, url, params: params, body: body, attempt: 1, request_options: request_options)
      end
    end

    def request_with_retry(method, url, params: {}, body: nil, request_options: nil)
      # max_retries counts total attempts and is floored at one: whether a
      # request reaches the wire at all must not depend on the retry budget.
      max_attempts = [ @config.max_retries, 1 ].max
      attempt = 0
      last_error = nil

      loop do
        attempt += 1
        break if attempt > max_attempts

        begin
          return single_request(method, url, params: params, body: body, attempt: attempt, request_options: request_options)
        rescue Fizzy::RateLimitError, Fizzy::NetworkError, Fizzy::APIError => e
          raise e unless e.retryable?

          last_error = e

          # Don't sleep if this was the last attempt
          break if attempt >= max_attempts

          delay = calculate_delay(attempt, e.retry_after)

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

    def single_request(method, url, params:, body:, attempt:, retry_count: 0, request_options: nil)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      @hooks.on_request_start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      result = begin
        headers = authenticated_headers(info, start_time, json_body: !body.nil?)
        response = @faraday.run_request(method, url, body, headers) do |req|
          req.params.merge!(params) if params.any?
          apply_request_options(req, request_options)
        end

        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url)
        result = RequestResult.new(status_code: response.status, duration: duration, error: refusal)
        @hooks.on_request_end(info, result)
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
        refused(e.error, info: info, start_time: start_time)
      end

      if failure.nil?
        result
      else
        error = faraday_failure(failure, info: info, start_time: start_time)
        # After a successful token refresh on 401, retry the request once
        if retry_count < 1 && replay_after_refresh?(error)
          single_request(method, url, params: params, body: body, attempt: attempt, retry_count: retry_count + 1,
            request_options: request_options)
        else
          raise error, cause: error.cause
        end
      end
    end

    # request_headers, with a failure to build them (the SDK's refusal of a
    # value, a token provider's own error) reported to on_request_end, so the
    # request's start is paired with its end. Re-raised as it was. A Faraday
    # error (a provider fetching its token over Faraday) is left to the
    # caller's rescue, which maps, scrubs and reports it as it maps any
    # transport failure of the request.
    def authenticated_headers(info, start_time, json_body: false)
      request_headers(json_body: json_body)
    rescue Faraday::Error
      raise
    rescue StandardError => e
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      @hooks.on_request_end(info, RequestResult.new(duration: duration, error: e))
      raise
    end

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
      before = headers.dup
      @auth_strategy.authenticate(headers)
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

    def single_request_raw(method, url, body:, content_type:, attempt:, request_options: nil)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      @hooks.on_request_start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      result = begin
        headers = authenticated_headers(info, start_time).merge("Content-Type" => content_type)
        response = @faraday.run_request(method, url, body, headers) do |req|
          apply_request_options(req, request_options)
        end

        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url)
        result = RequestResult.new(status_code: response.status, duration: duration, error: refusal)
        @hooks.on_request_end(info, result)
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
        refused(e.error, info: info, start_time: start_time)
      end

      if failure.nil?
        result
      else
        error = faraday_failure(failure, info: info, start_time: start_time)
        raise error, cause: error.cause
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
    def refused(error, info:, start_time:)
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      @hooks.on_request_end(info, RequestResult.new(duration: duration, error: error))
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
    def apply_request_options(req, request_options)
      unless request_options.nil? || request_options.empty?
        req.headers.merge!(request_options.headers)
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
    def off_origin_redirect_refusal(response, url)
      location = response.headers["location"].to_s
      target = Security.resolve_url(url, location) if REDIRECT_STATUSES.include?(response.status) && !location.empty?
      if target && !Security.same_origin?(target, @config.base_url)
        Fizzy::UsageError.new("Redirect off the Fizzy origin to #{Security.origin(target)} refused")
      elsif target && Security.userinfo?(target)
        Fizzy::UsageError.new("Redirect to a URL carrying credentials refused")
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
    def faraday_failure(exception, info:, start_time:)
      # Faraday::TimeoutError < Faraday::ServerError: named first, or a
      # stalled read classifies as a status-less api_error.
      if exception.is_a?(Faraday::TimeoutError) || \
          !(exception.is_a?(Faraday::ServerError) || exception.is_a?(Faraday::ClientError))
        transport_failure(exception, info: info, start_time: start_time)
      else
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        error = handle_error(exception)
        @hooks.on_request_end(info, RequestResult.new(
          status_code: exception.response&.dig(:status),
          duration: duration,
          error: error,
          retry_after: error.respond_to?(:retry_after) ? error.retry_after : nil
        ))
        error
      end
    end

    # Whether a 401 handle_error just refreshed for is sent again, once, with
    # the refreshed token; spends the refresh when it is.
    def replay_after_refresh?(error)
      replay = error.is_a?(Fizzy::AuthError) && error.http_status == 401 && @token_refreshed
      @token_refreshed = false if replay
      replay
    end

    # A transport failure — no HTTP response, so no status to map — as the
    # network error the caller and on_request_end both see: a timeout by name,
    # anything else as a connection failure, both retryable. Its cause is the
    # Faraday error's scrubbed stand-in ({Error.scrubbed_cause}).
    def transport_failure(exception, info:, start_time:)
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      message = exception.is_a?(Faraday::TimeoutError) ? "Request timed out" : "Connection failed"
      error = Fizzy::NetworkError.new(message, cause: exception)
      @hooks.on_request_end(info, RequestResult.new(duration: duration, error: error))
      error
    end

    def handle_error(error)
      status = error.response&.dig(:status)
      body = error.response&.dig(:body)
      headers = error.response&.dig(:headers) || {}

      retry_after = parse_retry_after(headers["Retry-After"] || headers["retry-after"])
      request_id = headers["X-Request-Id"] || headers["x-request-id"]

      err = case status
      when 401
        # Try token refresh; flag for caller to retry
        @token_refreshed = @token_provider&.refreshable? && @token_provider.refresh
        Fizzy::AuthError.new("Authentication failed")
      when 403
        Fizzy::ForbiddenError.new("Access denied")
      when 404
        Fizzy::NotFoundError.new("Resource", "unknown")
      when 429
        Fizzy::RateLimitError.new(retry_after: retry_after)
      when 400, 422
        message = Security.truncate(Fizzy.parse_error_message(body) || "Validation failed")
        Fizzy::ValidationError.new(message, http_status: status)
      when 500
        Fizzy::APIError.new("Server error (500)", http_status: 500, retryable: true)
      when 502, 503, 504
        Fizzy::APIError.new("Gateway error (#{status})", http_status: status, retryable: true)
      else
        message = Security.truncate(Fizzy.parse_error_message(body) || "Request failed (HTTP #{status})")
        Fizzy::APIError.from_status(status || 0, message)
      end

      err.instance_variable_set(:@request_id, request_id) if request_id
      err
    end

    # Where a request goes. Every request this stack sends carries the client's
    # credential (the bearer token or the session cookie), so an absolute URL
    # is taken only on the configured base URL's origin; anything else is
    # refused as a usage error before a request is built, as Rust's client
    # refuses it. Nor may it carry userinfo. Plain http stays refused off
    # localhost. No message echoes the URL, whose path or query may be signed:
    # only its origin.
    # @raise [UsageError] for an absolute URL off the base URL's origin
    def build_url(path)
      if path.match?(%r{\Ahttps?://}i)
        if !path.match?(%r{\Ahttps://}i) && !Security.localhost?(path)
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

    def calculate_delay(attempt, server_retry_after)
      return server_retry_after if server_retry_after&.positive?

      # Exponential backoff: base_delay * 2^(attempt-1) + jitter
      base = @config.base_delay * (2**(attempt - 1))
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

    # @return [String, nil] the URL that answered: the URL the request was
    #   sent to, after a request_options +configure+ or a transport
    #   middleware rewrote it. Pagination resolves a relative Link against it.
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
