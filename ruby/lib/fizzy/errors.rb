# frozen_string_literal: true

require "json"

# Error types and codes for the Fizzy SDK.
module Fizzy
  # Error codes for API responses
  module ErrorCode
    USAGE = "usage"
    NOT_FOUND = "not_found"
    AUTH = "auth_required"
    FORBIDDEN = "forbidden"
    RATE_LIMIT = "rate_limit"
    NETWORK = "network"
    API = "api_error"
    AMBIGUOUS = "ambiguous"
    VALIDATION = "validation"
    CACHE_MISS = "cache_miss"
    # A read made with freshness :require that the server did not confirm
    # fresh ({NotConfirmedError}).
    NOT_CONFIRMED = "not_confirmed"
    # A create whose key the server refused in a way that leaves unknown
    # whether it happened ({OutcomeUnknownError}).
    OUTCOME_UNKNOWN = "outcome_unknown"
  end

  # Exit codes for CLI tools
  module ExitCode
    OK = 0
    USAGE = 1
    NOT_FOUND = 2
    AUTH = 3
    FORBIDDEN = 4
    RATE_LIMIT = 5
    NETWORK = 6
    API = 7
    AMBIGUOUS = 8
    VALIDATION = 9
    # 10 is basecamp-sdk's LIMIT_EXCEEDED, which Fizzy has no use for; kept
    # free so a code means the same in both SDKs.
    CACHE_MISS = 11
  end

  # Base error class for all Fizzy SDK errors.
  # Provides structured error handling with codes, hints, and CLI exit codes.
  #
  # @example Catching errors
  #   begin
  #     client.boards.list
  #   rescue Fizzy::Error => e
  #     puts "#{e.code}: #{e.message}"
  #     puts "Hint: #{e.hint}" if e.hint
  #     exit e.exit_code
  #   end
  class Error < StandardError
    # @return [String] error category code
    attr_reader :code

    # @return [String, nil] user-friendly hint for resolving the error
    attr_reader :hint

    # @return [Integer, nil] HTTP status code that caused the error
    attr_reader :http_status

    # @return [Boolean] whether the operation can be retried
    attr_reader :retryable

    # @return [Integer, nil] seconds to wait before retrying (for rate limits)
    attr_reader :retry_after

    # @return [String, nil] X-Request-Id from the response
    attr_reader :request_id

    # @return [String, nil] the Idempotency-Key the failed create sent
    #   (README, "Idempotency keys"); nil for any other request
    attr_reader :idempotency_key

    # @return [Exception, nil] original error that caused this error. A
    #   Faraday error is kept as a stand-in, see {Error.scrubbed_cause}.
    attr_reader :cause

    # @param code [String] error category code
    # @param message [String] error message
    # @param hint [String, nil] user-friendly hint
    # @param http_status [Integer, nil] HTTP status code
    # @param retryable [Boolean] whether operation can be retried
    # @param retry_after [Integer, nil] seconds to wait before retry
    # @param request_id [String, nil] X-Request-Id from response
    # @param cause [Exception, nil] underlying cause
    def initialize(code:, message:, hint: nil, http_status: nil, retryable: false, retry_after: nil, request_id: nil, cause: nil)
      super(message)
      @code = code
      @hint = hint
      @http_status = http_status
      @retryable = retryable
      @retry_after = retry_after
      @request_id = request_id
      @cause = Error.scrubbed_cause(cause)
    end

    # The exception an SDK error may keep as its cause. A Faraday error holds
    # the request it failed on: raise_error builds its status errors from the
    # request env, Authorization or Cookie header and body included, an
    # adapter may attach the env to a transport error too, and
    # Faraday::Error#inspect renders it. An app that logs or reports the SDK's
    # error (an error tracker walks #cause) would publish the credential. So a
    # Faraday error stands in by a fresh instance of its class with its
    # message and its backtrace alone: no response, and no wrapped exception,
    # whose own cause chain can lead back to a request-bearing error. The
    # original is never changed. Anything else is kept as it is.
    # @api private
    # @param exception [Exception, nil]
    # @return [Exception, nil]
    def self.scrubbed_cause(exception)
      if defined?(::Faraday::Error) && exception.is_a?(::Faraday::Error)
        stand_in = exception.class.allocate
        Exception.instance_method(:initialize).bind_call(stand_in, exception.message)
        stand_in.instance_variable_set(:@wrapped_exception, nil)
        stand_in.instance_variable_set(:@response, nil)
        stand_in.set_backtrace(exception.backtrace) if exception.backtrace
        stand_in
      else
        exception
      end
    end

    # Returns the exit code for CLI applications.
    # @return [Integer]
    def exit_code
      self.class.exit_code_for(@code)
    end

    # Returns whether this error can be retried.
    # @return [Boolean]
    def retryable?
      @retryable
    end

    # Maps error codes to exit codes.
    # @param code [String]
    # @return [Integer]
    def self.exit_code_for(code)
      case code
      when ErrorCode::USAGE then ExitCode::USAGE
      when ErrorCode::NOT_FOUND then ExitCode::NOT_FOUND
      when ErrorCode::AUTH then ExitCode::AUTH
      when ErrorCode::FORBIDDEN then ExitCode::FORBIDDEN
      when ErrorCode::RATE_LIMIT then ExitCode::RATE_LIMIT
      when ErrorCode::NETWORK then ExitCode::NETWORK
      when ErrorCode::API then ExitCode::API
      when ErrorCode::AMBIGUOUS then ExitCode::AMBIGUOUS
      when ErrorCode::VALIDATION then ExitCode::VALIDATION
      when ErrorCode::CACHE_MISS then ExitCode::CACHE_MISS
      when ErrorCode::NOT_CONFIRMED, ErrorCode::OUTCOME_UNKNOWN then ExitCode::API
      else ExitCode::API
      end
    end
  end

  # Raised when there's a usage error (invalid arguments, missing config).
  class UsageError < Error
    def initialize(message, hint: nil)
      super(code: ErrorCode::USAGE, message: message, hint: hint)
    end
  end

  # Raised when a resource is not found (404).
  class NotFoundError < Error
    def initialize(resource, identifier, hint: nil)
      super(
        code: ErrorCode::NOT_FOUND,
        message: "#{resource} not found: #{identifier}",
        hint: hint,
        http_status: 404
      )
    end
  end

  # Raised when authentication fails (401).
  # A credential the SDK refused before sending it has no status (http_status: nil).
  class AuthError < Error
    def initialize(message = "Authentication required", hint: nil, cause: nil, http_status: 401)
      super(
        code: ErrorCode::AUTH,
        message: message,
        hint: hint || "Check your access token or session cookie",
        http_status: http_status,
        cause: cause
      )
    end
  end

  # Raised when access is denied (403).
  class ForbiddenError < Error
    def initialize(message = "Access denied", hint: nil)
      super(
        code: ErrorCode::FORBIDDEN,
        message: message,
        hint: hint || "You do not have permission to access this resource",
        http_status: 403
      )
    end
  end

  # Raised when rate limited (429).
  class RateLimitError < Error
    def initialize(retry_after: nil, cause: nil)
      hint = retry_after ? "Try again in #{retry_after} seconds" : "Please slow down requests"
      super(
        code: ErrorCode::RATE_LIMIT,
        message: "Rate limit exceeded",
        hint: hint,
        http_status: 429,
        retryable: true,
        retry_after: retry_after,
        cause: cause
      )
    end
  end

  # Raised when there's a network error (connection, timeout, DNS).
  class NetworkError < Error
    def initialize(message = "Network error", cause: nil)
      super(
        code: ErrorCode::NETWORK,
        message: message,
        hint: cause&.message || "Check your network connection",
        retryable: true,
        cause: cause
      )
    end
  end

  # Raised for generic API errors.
  class APIError < Error
    def initialize(message, http_status: nil, hint: nil, retryable: false, cause: nil)
      super(
        code: ErrorCode::API,
        message: message,
        hint: hint,
        http_status: http_status,
        retryable: retryable,
        cause: cause
      )
    end

    # Creates an APIError from an HTTP status code.
    # @param status [Integer] HTTP status code
    # @param message [String, nil] optional error message
    # @return [APIError]
    def self.from_status(status, message = nil)
      message ||= "Request failed (HTTP #{status})"
      retryable = status >= 500 && status < 600
      new(message, http_status: status, retryable: retryable)
    end
  end

  # Raised when a server that honours Idempotency-Key refuses a create's key
  # in a way that leaves unknown whether the create happened (README,
  # "Idempotency keys", "Refusals"): a 409 +idempotency_outcome_unknown+ (an
  # earlier attempt failed after it may have committed), a 409
  # +idempotency_unreplayable+ (an earlier attempt succeeded and its answer
  # can't be replayed), or a 410 +idempotency_key_expired+ (the key is older
  # than the server's window).
  #
  # Never retryable. Check whether the create happened, or resend it under
  # {#idempotency_key} (pass it as the +Idempotency-Key+ request option
  # header). An {APIError}, so a handler for API errors still catches it; its
  # code is +outcome_unknown+, and it exits 7 (+api_error+'s exit code).
  class OutcomeUnknownError < APIError
    # @param message [String]
    # @param idempotency_key [String] the Idempotency-Key the request sent
    # @param http_status [Integer] the refusal's status (409 or 410)
    # @param hint [String, nil]
    # @param request_id [String, nil]
    # @param retry_after [Integer, nil]
    def initialize(message, idempotency_key:, http_status:, hint: nil, request_id: nil, retry_after: nil)
      super(message, http_status: http_status, \
        hint: hint || "Check whether it happened, or resend it under the same Idempotency-Key", retryable: false)
      @code = ErrorCode::OUTCOME_UNKNOWN
      @request_id = request_id
      @retry_after = retry_after
      @idempotency_key = idempotency_key
    end
  end

  # Raised when a read made with +RequestOptions.new(freshness: :require)+
  # succeeded but the server did not confirm it reflects the client's writes
  # (README, "Read-your-writes tokens"): the response said +Freshness: stale+
  # or +invalid+, or nothing at all, or no server answered it (a cache-only
  # read).
  #
  # Not one of the status-mapped errors, and never retryable: the SDK does
  # not resend the read. Keep the write's pending state, and read again with
  # +:require+ while a token is live; once none is, fall back to a plain read.
  class NotConfirmedError < Error
    # @return [String] what the response said: "stale", "invalid" or "unknown"
    attr_reader :freshness

    # @param freshness [String] "stale", "invalid" or "unknown"
    # @param http_status [Integer, nil] the response's status (nil for a
    #   cache-only read, which no server answered)
    def initialize(freshness:, http_status:)
      @freshness = freshness
      super(
        code: ErrorCode::NOT_CONFIRMED,
        message: "Read not confirmed fresh (Freshness: #{freshness})",
        hint: "The server did not confirm this read reflects your writes; keep the pending state and read again.",
        http_status: http_status,
        retryable: false
      )
    end
  end

  # Raised when a name/identifier matches multiple resources.
  class AmbiguousError < Error
    # @return [Array<String>] list of matching resources
    attr_reader :matches

    def initialize(resource, matches: [])
      @matches = matches
      hint = if matches.any? && matches.length <= 5
               "Did you mean: #{matches.join(", ")}"
      else
               "Be more specific"
      end
      super(
        code: ErrorCode::AMBIGUOUS,
        message: "Ambiguous #{resource}",
        hint: hint
      )
    end
  end

  # Raised for validation errors (400, 422).
  class ValidationError < Error
    # @return [String, nil] the response body of a 422: Fizzy describes the
    #   fields it objected to there, as Rails' {"field": ["message", ...]}.
    #   nil for a 400, for a 422 with an empty body, and for one over
    #   Security::MAX_ERROR_BODY_BYTES.
    attr_reader :body

    def initialize(message, hint: nil, http_status: 400, body: nil)
      super(
        code: ErrorCode::VALIDATION,
        message: message,
        hint: hint,
        http_status: http_status
      )
      @body = body
    end
  end

  # Raised when a cache-only read found nothing (basecamp-sdk SPEC §6
  # cache_miss, §13 "Request Executor"): an executor raised
  # {Executor::CacheMiss}, a 504 answered a request whose Cache-Control
  # carried only-if-cached, or a {CachePolicy::CACHE_ONLY} read the SDK's
  # ETag store ({Cache}) could not answer (§13 "Cache Policy and Reactive
  # Reads"), nothing sent. Not retryable: the request asked not to reach the
  # origin, and a resend cannot change the answer.
  class CacheMissError < Error
    # @param message [String] error message
    # @param http_status [Integer, nil] 504 when a status said so; nil for the typed miss
    # @param hint [String, nil] user-friendly hint
    # @param cause [Exception, nil] underlying cause
    def initialize(message = "Cache-only read found nothing", http_status: nil, hint: nil, cause: nil)
      super(
        code: ErrorCode::CACHE_MISS,
        message: message,
        hint: hint || "Nothing is cached for this request; read it from the network.",
        http_status: http_status,
        retryable: false,
        cause: cause
      )
    end
  end

  # Maps an HTTP response to the appropriate error class.
  #
  # @param status [Integer] HTTP status code
  # @param body [String, nil] response body (will attempt JSON parse)
  # @param retry_after [Integer, nil] Retry-After header value
  # @return [Error]
  def self.error_from_response(status, body = nil, retry_after: nil)
    message = parse_error_message(body) || "Request failed"

    case status
    when 400
      ValidationError.new(message, http_status: status)
    when 422
      validation_error(body)
    when 401
      AuthError.new(message)
    when 403
      ForbiddenError.new(message)
    when 404
      NotFoundError.new("Resource", "unknown")
    when 429
      RateLimitError.new(retry_after: retry_after)
    when 500
      APIError.new("Server error (500)", http_status: 500, retryable: true)
    when 502, 503, 504
      APIError.new("Gateway error (#{status})", http_status: status, retryable: true)
    else
      APIError.from_status(status, message)
    end
  end

  # Parses error message from response body.
  # A body a caller's Faraday middleware already parsed is read as its JSON,
  # as {validation_error} and a delegated DefaultExecutor read it.
  # @param body [String, Hash, Array, nil]
  # @return [String, nil]
  def self.parse_error_message(body)
    body = body_text(body)
    return nil if body.empty?

    # Guard against oversized error bodies before parsing
    Fizzy::Security.check_body_size!(body, Fizzy::Security::MAX_ERROR_BODY_BYTES, "Error")

    data = JSON.parse(body)
    msg = [ data["error"], data["message"] ].find { |m| m.is_a?(String) } if data.is_a?(Hash)
    msg ? Fizzy::Security.truncate(msg) : nil
  rescue JSON::ParserError, Fizzy::APIError
    # Return nil on parse errors or oversized bodies to preserve normal error type mapping
    nil
  end

  # A response body as text: a Hash or Array that a caller's Faraday
  # middleware already parsed (conn.response :json) as its JSON, anything
  # else as its string.
  # @param body [String, Hash, Array, nil]
  # @return [String]
  def self.body_text(body)
    body.is_a?(Hash) || body.is_a?(Array) ? JSON.generate(body) : body.to_s
  end

  # Maps a 422. Fizzy answers one with {"error": "..."}, or with Rails'
  # per-field errors, {"avatar": ["must be a JPEG, PNG, GIF, or WebP image"]}
  # (Fizzy's docs/api/README.md, "Error Responses"). The error keeps the body
  # for a caller that wants the fields themselves; see {.validation_message}
  # for its message.
  # A body a caller's Faraday middleware already parsed (conn.response :json)
  # arrives as a Hash or Array, and is kept as its JSON.
  # @param body [String, Hash, Array, nil]
  # @return [ValidationError]
  def self.validation_error(body)
    text = body_text(body)
    kept = text if !text.empty? && text.bytesize <= Fizzy::Security::MAX_ERROR_BODY_BYTES
    ValidationError.new(Fizzy::Security.truncate(validation_message(kept)), http_status: 422, body: kept)
  end

  # The message for a 422: the server's own non-empty "error" string, then
  # its "message" string; failing those, the field errors, each
  # "field: message, message", joined with "; " in sorted key order (byte
  # order, as every SDK sorts); failing that, "Validation failed". A field's
  # value counts when it is a non-empty string or a list of strings (empty
  # strings and nulls dropped); any other value is skipped. A list-valued
  # "message" or "error" is a field like any other.
  # @param body [String, nil]
  # @return [String]
  def self.validation_message(body)
    data = begin
      JSON.parse(body.to_s)
    rescue JSON::ParserError
      nil
    end

    if data.is_a?(Hash)
      server = [ data["error"], data["message"] ].find { |m| m.is_a?(String) && !m.empty? }
      server || field_errors_message(data) || "Validation failed"
    else
      "Validation failed"
    end
  end

  # Rails' field errors rendered "field: message, message", joined with "; "
  # in sorted key order, or nil when no field has a usable message.
  # @param data [Hash]
  # @return [String, nil]
  def self.field_errors_message(data)
    parts = data.keys.sort.filter_map do |field|
      messages = field_messages(data[field])
      "#{field}: #{messages.join(", ")}" unless messages.empty?
    end
    parts.join("; ") unless parts.empty?
  end
  private_class_method :field_errors_message

  # A field's messages: one non-empty string, or a list of strings and nils.
  # @return [Array<String>]
  def self.field_messages(value)
    case value
    when String
      value.empty? ? [] : [ value ]
    when Array
      value.all? { |m| m.nil? || m.is_a?(String) } ? value.compact.reject(&:empty?) : []
    else
      []
    end
  end
  private_class_method :field_messages
end
