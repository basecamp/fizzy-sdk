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
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil)
      @config = config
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
    # @return [Response]
    def get(path, params: {})
      request(:get, path, params: params)
    end

    # Performs a GET request to an absolute URL.
    # Used for endpoints not on the base API.
    # @param url [String] absolute URL
    # @param params [Hash] query parameters
    # @return [Response]
    def get_absolute(url, params: {})
      request(:get, url, params: params)
    end

    # Performs a POST request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior (true for idempotent POSTs)
    # @return [Response]
    def post(path, body: nil, retryable: nil)
      request(:post, path, body: body, retryable: retryable)
    end

    # Performs a PUT request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @return [Response]
    def put(path, body: nil)
      request(:put, path, body: body)
    end

    # Performs a PATCH request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @return [Response]
    def patch(path, body: nil)
      request(:patch, path, body: body)
    end

    # Performs a DELETE request.
    # @param path [String] URL path
    # @param retryable [Boolean, nil] override retry behavior
    # @return [Response]
    def delete(path, retryable: nil)
      request(:delete, path, retryable: retryable)
    end

    # Performs a POST request with raw binary data.
    # Used for file uploads.
    # @param path [String] URL path
    # @param body [String, IO] raw binary data
    # @param content_type [String] MIME content type
    # @return [Response]
    def post_raw(path, body:, content_type:)
      url = build_url(path)
      single_request_raw(:post, url, body: body, content_type: content_type, attempt: 1)
    end

    # Fetches all pages of a paginated resource.
    #
    # Each request goes through the page read's {#fetch_page}, and each Link rel="next" is resolved and origin-checked by the same helper
    # the page read uses ({#next_page_url}), so the two cannot disagree about
    # what page 1 or the next page is.
    # @param path [String] initial URL path
    # @param params [Hash] query parameters
    # @yield [Hash] each item from the response
    # @return [Enumerator] if no block given
    def paginate(path, params: {}, &block)
      return to_enum(:paginate, path, params: params) unless block

      url = build_url(path)
      page = 1
      @hooks.on_paginate(url, page)
      response, items = fetch_page(url, params: params, page: page)

      loop do
        items.each(&block)

        next_url = next_page_url(response, url)
        break if next_url.nil? || page >= @config.max_pages

        page += 1
        @hooks.on_paginate(next_url, page)
        response, items = fetch_page(next_url, params: {}, page: page)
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
    # @return [Page] this page's items, continuation and X-Total-Count
    # @raise [UsageError] when the continuation is not an absolute same-origin
    #   URL on the path +path+ builds, or when the first page's +path+ is an
    #   absolute URL
    def read_page(path, params: {}, continuation: nil)
      first_url = build_url(first_page_path!(path))

      if continuation.nil? || continuation == ""
        url = first_url
        response, items = fetch_page(url, params: params, page: 1)
      else
        url = validate_continuation!(continuation, first_url: first_url)
        response, items = fetch_page(url, params: {}, page: "continued")
      end

      Page.new(items: items, next_continuation: next_page_url(response, url),
        total_count: parse_total_count(response.headers))
    end

    private

    # One page's GET (with the GET retry policy) and its parse, shared by the
    # walk and the page read: both send page 1 as build_url(path) with +params+
    # and every later page as a bare GET to its URL.
    # @return [Array(Response, Object)] response, parsed items
    def fetch_page(url, params:, page:)
      response = get(url, params: params)
      Security.check_body_size!(response.body, Security::MAX_RESPONSE_BODY_BYTES)

      begin
        [ response, JSON.parse(response.body) ]
      rescue JSON::ParserError => e
        raise Fizzy::APIError.new(
          "Failed to parse paginated response (page #{page}): #{Security.truncate(e.message)}"
        )
      end
    end

    # The response's Link rel="next" target resolved against +request_url+ (the
    # URL that answered: this transport follows no redirects), or nil when there
    # is none. Shared by the walk (before following it) and the page read
    # (before handing it out).
    # @raise [APIError] when the resolved URL is not same-origin with +request_url+
    def next_page_url(response, request_url)
      raw = parse_next_link(response.headers["Link"])
      next_url = raw && Security.resolve_url(request_url, raw)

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
    # its canonical lowercase form, as {#build_url} sniffs it, so the URL that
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
      end
    end

    def request(method, path, params: {}, body: nil, retryable: nil)
      url = build_url(path)
      should_retry = retryable.nil? ? (method != :post) : retryable

      if should_retry
        request_with_retry(method, url, params: params, body: body)
      else
        single_request(method, url, params: params, body: body, attempt: 1)
      end
    end

    def request_with_retry(method, url, params: {}, body: nil)
      # max_retries counts total attempts and is floored at one: whether a
      # request reaches the wire at all must not depend on the retry budget.
      max_attempts = [ @config.max_retries, 1 ].max
      attempt = 0
      last_error = nil

      loop do
        attempt += 1
        break if attempt > max_attempts

        begin
          return single_request(method, url, params: params, body: body, attempt: attempt)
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

    def single_request(method, url, params:, body:, attempt:, retry_count: 0)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      @hooks.on_request_start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      result = begin
        headers = authenticated_headers(info, start_time)
        response = @faraday.run_request(method, url, body, headers) do |req|
          req.params.merge!(params) if params.any?
        end

        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url)
        result = RequestResult.new(status_code: response.status, duration: duration, error: refusal)
        @hooks.on_request_end(info, result)
        raise refusal if refusal

        Response.new(
          body: response.body,
          status: response.status,
          headers: response.headers
        )
      rescue Faraday::Error => e
        # Only kept: see faraday_failure.
        failure = e
      end

      if failure.nil?
        result
      else
        error = faraday_failure(failure, info: info, start_time: start_time)
        # After a successful token refresh on 401, retry the request once
        if retry_count < 1 && replay_after_refresh?(error)
          single_request(method, url, params: params, body: body, attempt: attempt, retry_count: retry_count + 1)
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
    def authenticated_headers(info, start_time)
      request_headers
    rescue Faraday::Error
      raise
    rescue StandardError => e
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      @hooks.on_request_end(info, RequestResult.new(duration: duration, error: e))
      raise
    end

    def request_headers
      headers = {
        "User-Agent" => USER_AGENT,
        "Accept" => "application/json"
      }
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

    def single_request_raw(method, url, body:, content_type:, attempt:)
      info = RequestInfo.new(method: method.to_s.upcase, url: url, attempt: attempt)
      @hooks.on_request_start(info)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      failure = nil
      result = begin
        headers = authenticated_headers(info, start_time).merge("Content-Type" => content_type)
        response = @faraday.run_request(method, url, body, headers)

        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        refusal = off_origin_redirect_refusal(response, url)
        result = RequestResult.new(status_code: response.status, duration: duration, error: refusal)
        @hooks.on_request_end(info, result)
        raise refusal if refusal

        Response.new(
          body: response.body,
          status: response.status,
          headers: response.headers
        )
      rescue Faraday::Error => e
        # Only kept: see faraday_failure.
        failure = e
      end

      if failure.nil?
        result
      else
        error = faraday_failure(failure, info: info, start_time: start_time)
        raise error, cause: error.cause
      end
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

    def build_url(path)
      if path.start_with?("https://")
        return path
      elsif path.start_with?("http://")
        return path if Security.localhost?(path)
        raise Fizzy::UsageError.new("URL must use HTTPS: #{path}")
      end

      path = "/#{path}" unless path.start_with?("/")
      "#{@config.base_url}#{path}"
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

    def initialize(body:, status:, headers:)
      @body = body
      @status = status
      @headers = headers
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
