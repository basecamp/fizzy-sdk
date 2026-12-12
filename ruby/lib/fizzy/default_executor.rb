# frozen_string_literal: true

module Fizzy
  # The SDK's own stack as a request executor (basecamp-sdk SPEC §13 "Request
  # Executor"): auth with 401 refresh-and-replay, retry of an idempotent
  # request as its {RetryPolicy} says (every method but POST, unless the
  # operation says otherwise, as the SDK has always done; a non-idempotent
  # request is sent once whatever its policy, and a streamed body is retried
  # when it can be opened again), the off-origin redirect refusal,
  # per-call headers and +configure+, and Faraday beneath: exactly what a
  # {Client} built with no executor uses. Its {#call} returns the final
  # response whatever its status; a transport failure that outlives the
  # retries raises {NetworkError}, and a refusal (an off-origin redirect, an
  # unsendable credential) its {Fizzy::Error}, already mapped, so a client on
  # an app executor that wraps this one surfaces it as itself.
  #
  # It keeps no ETag store ({Client}'s +cache:+ belongs to a client with no
  # executor, and DefaultExecutor takes none), so it never marks a response +not_modified+
  # (basecamp-sdk SPEC §13 "Revalidated responses"): a 304 it is answered
  # comes back as the 304. A wrapper that answers that 304 from its own
  # store returns the stored 200 marked +not_modified: true+.
  #
  # It sends no downloads: +uploads.download+ on a client built on it, or on
  # a wrapper that hands it the download's request, raises {UsageError}
  # before anything is sent.
  #
  # Public so an app can wrap it rather than replace it: to log, or to send
  # some operations through its own runtime and the rest through this.
  #
  # @example Route one operation to the app's runtime, everything else to the SDK's stack
  #   default = Fizzy::DefaultExecutor.new(config: config, token_provider: provider)
  #   executor = lambda do |request|
  #     request.operation_id == "CreateDirectUpload" ? my_runtime.call(request) : default.call(request)
  #   end
  #   client = Fizzy::Client.new(config: config, executor: executor)
  class DefaultExecutor
    # @param config [Config] configuration (timeouts, retry cap, base URL for the origin checks)
    # @param token_provider [TokenProvider, nil] token provider
    # @param auth_strategy [AuthStrategy, nil] authentication strategy (CookieAuth, BearerAuth)
    # @param hooks [Hooks, nil] request hooks for this stack's own attempts and
    #   retries. None by default: a client on this executor already fires its
    #   hooks once per call, and giving both the same hooks would count each
    #   request twice.
    # @param faraday [#call, nil] the Faraday seam, as {Client#initialize} takes it
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil)
      raise ArgumentError, "provide either token_provider or auth_strategy, not both" if token_provider && auth_strategy
      raise ArgumentError, "provide token_provider or auth_strategy" if !token_provider && !auth_strategy

      @http = Http.new(config: config, token_provider: token_provider, auth_strategy: auth_strategy, \
        hooks: hooks || NoopHooks.new, faraday: faraday)
    end

    # True: the default stack wraps a body with +on_progress+ in a reader that
    # reports each chunk as Net::HTTP takes it for the socket (cumulative
    # bytes; the last report equals the length when it is known).
    # @return [Boolean]
    def supports_upload_progress?
      true
    end

    # @param request [ExecutorRequest]
    # @return [ExecutorResponse]
    # @raise [Fizzy::Error] when the request could not be sent or was refused
    def call(request)
      @http.execute_default(request)
    end
  end
end
