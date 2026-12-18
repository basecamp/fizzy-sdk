# frozen_string_literal: true

module Fizzy
  # A request the SDK hands an executor (basecamp-sdk SPEC §13 "Request
  # Executor"). Built once per call, or per page of a walk; never changed
  # after it is handed over.
  #
  # - +operation+: the {OperationInfo} of the service call it belongs to, or
  #   nil for a raw path call ({Client#get} and friends).
  # - +operation_id+: the canonical operation id (e.g. "ListBoards"), or nil.
  # - +method+: upper-case HTTP method.
  # - +url+: absolute URL with its query, on the API origin.
  # - +headers+: User-Agent, Accept and Content-Type as the SDK sets them, plus
  #   the caller's validated headers: the complete set. An executor SETS each
  #   one, replacing any value its own stack adds under the same name (an
  #   interceptor that appends a User-Agent doubles it). Never Authorization
  #   or Cookie: the executor authenticates, adding headers of its own. The
  #   one exception is a +skip_auth+ request, which may carry its own Cookie.
  # - +body+: a {RequestBody}, or nil.
  # - +idempotent+: whether resending after a lost answer is safe: what the
  #   default stack resends, every method but POST (PATCH included, as
  #   Fizzy's PATCH updates are), unless the operation says otherwise (a
  #   DELETE marked not retryable, a POST marked retryable).
  # - +retry_policy+: the {RetryPolicy} the default executor would apply,
  #   read-only. The SDK never retries under an app executor; one that wants
  #   the SDK's behaviour honours this. Left nil on a request built by hand,
  #   the default executor derives one from +idempotent+; to send once, give
  #   {RetryPolicy.once}. The default executor retries only a request marked
  #   +idempotent+ (false by default), whatever policy it carries.
  # - +request_options+: the call's {RequestOptions}, values untouched (an
  #   empty RequestOptions when the call gave none), but for the cache
  #   policy: on a request that is not a GET, a {CachePolicy::KEY} value
  #   other than default is handed over as {CachePolicy::DEFAULT}
  #   (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
  # - +skip_auth+: send without the client's auth strategy. Set by
  #   {MagicLinkFlow} on every request it builds: a sign-in is
  #   pre-authentication bootstrap, so the only credential it sends is its
  #   own Cookie header, carried in +headers+ (none to create the session,
  #   the +pending_authentication_token+ cookie to redeem the code). False
  #   for every generated operation called normally. {DefaultExecutor} runs
  #   no auth strategy on any attempt of such a request, refreshes no token
  #   on its 401, and sends its Cookie as given; every other protection
  #   still applies. An app executor that does its own auth should honour
  #   it too: add no session credentials (no Authorization, no Cookie of its
  #   own) to a request that sets it.
  ExecutorRequest = Data.define(:operation, :operation_id, :method, :url, :headers, :body, :idempotent,
    :retry_policy, :request_options, :skip_auth) do
    def initialize(method:, url:, operation: nil, operation_id: nil, headers: {}, body: nil, idempotent: false,
      retry_policy: nil, request_options: RequestOptions::EMPTY, skip_auth: false)
      super
    end

    # @return [Boolean]
    def idempotent?
      idempotent
    end

    # @return [Boolean]
    def skip_auth?
      skip_auth
    end

    # A header's value, looked up case-insensitively.
    # @param name [String]
    # @return [String, nil]
    def header(name)
      headers.find { |key, _| key.to_s.casecmp?(name) }&.last
    end

    # As Data renders it, with each credential header (Authorization, Cookie
    # and the rest {Security.redact_headers} names) as [REDACTED]: a
    # MagicLinkFlow request carries the pending cookie, and an app executor
    # may add its own credential with #with.
    def inspect
      shown = headers.is_a?(Hash) ? with(headers: Security.redact_headers(headers)) : self
      Data.instance_method(:inspect).bind_call(shown)
    end
    alias_method :to_s, :inspect

    def pretty_print(pp)
      pp.text(inspect)
    end
  end
end
