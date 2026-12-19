# frozen_string_literal: true

module Fizzy
  # Main client for the Fizzy API.
  #
  # Client holds shared resources and provides service accessors for all
  # 15 Fizzy services. Unlike Basecamp's Client -> AccountClient pattern,
  # Fizzy does not require an account ID -- all services are available
  # directly on the Client, and take +account_id:+ on each call.
  #
  # @example Basic usage
  #   config = Fizzy::Config.from_env
  #   token_provider = Fizzy::StaticTokenProvider.new(ENV["FIZZY_ACCESS_TOKEN"])
  #   client = Fizzy::Client.new(config: config, token_provider: token_provider)
  #
  #   boards = client.boards.list.to_a
  #   card = client.cards.get(board_id: 1, card_id: 42)
  #
  # @example With custom hooks
  #   require "logger"
  #   logger = Logger.new($stdout)
  #   hooks = Fizzy::LoggerHooks.new(logger)
  #
  #   client = Fizzy::Client.new(
  #     config: config,
  #     token_provider: token_provider,
  #     hooks: hooks
  #   )
  class Client
    # @return [Config] client configuration
    attr_reader :config

    # Creates a new Fizzy API client.
    #
    # @param config [Config] configuration settings
    # @param token_provider [TokenProvider, nil] token provider (deprecated, use auth_strategy)
    # @param auth_strategy [AuthStrategy, nil] authentication strategy
    # @param hooks [Hooks, nil] observability hooks
    # @param faraday [#call, nil] the app's transport seam: called once with the
    #   API Faraday::Connection as it is built, after the SDK's middleware and
    #   adapter, to add middleware or replace the adapter. Each call's
    #   {RequestOptions} ride in +env.request.context[Fizzy::RequestOptions::CONTEXT_KEY]+.
    # @param executor [#call, nil] the app's request executor ({Executor}): any
    #   object whose +call(request)+ takes a {ExecutorRequest} and returns an
    #   {ExecutorResponse}. Every API request then goes through it, once per
    #   call (once per page of a walk): the SDK neither authenticates (no token
    #   or session is needed), retries nor follows redirects, and a call whose
    #   request options carry +configure+ is refused. Hooks still fire, once
    #   per execute. An executor whose cache revalidated a GET with the origin
    #   and was answered 304 returns the stored 200 with +not_modified: true+,
    #   which the hooks see as +from_cache+ (basecamp-sdk SPEC §13 "Revalidated
    #   responses"). Cannot be combined with +faraday:+, which belongs to the
    #   default stack ({DefaultExecutor}).
    # @param cache [Cache, nil] the SDK's ETag store (basecamp-sdk SPEC §17
    #   "ETag Caching"), off by default. With one, every GET this client sends
    #   sends the stored ETag as If-None-Match, a 304 is answered from the
    #   store as a 200 (the hooks see +from_cache+), and a 2xx with an ETag is
    #   stored with its Link, X-Total-Count and final URL, so a walk or page
    #   read answered from the store resolves its next page as the network
    #   would. Entries are keyed on the URL and every header the SDK builds
    #   the request with (its User-Agent and Accept, and everything the auth
    #   strategy sets: Authorization, Cookie, any other), so two identities
    #   the auth strategy tells apart never share one. A credential added
    #   below the SDK, by a Faraday middleware or adapter installed through
    #   +faraday:+, is not part of the key: an app whose transport switches
    #   sessions itself gives each session its own {Cache}. Entries are
    #   removed on 401, 403, 404 and 410. A
    #   call carrying request-option headers or +configure+ bypasses the store.
    #   Each call's {CachePolicy} decides how a read uses it: default
    #   revalidates, {CachePolicy::CACHE_ONLY} answers from the store without
    #   sending (nothing stored is {CacheMissError}),
    #   {CachePolicy::NETWORK_ONLY} goes to the origin with
    #   +Cache-Control: no-cache+. A failed store write never fails the GET.
    #   One {Cache} object may be shared by clients and threads; within a
    #   process, share one object per directory, since the lock that keeps a
    #   304's merge from undoing a concurrent removal is the object's. Two
    #   objects or two processes over one directory are not guarded against
    #   each other. Cannot be combined
    #   with +executor:+, whose cache is its own.
    # @example A client with the ETag store
    #   client = Fizzy::Client.new(config: config, token_provider: provider,
    #     cache: Fizzy::Cache.new(dir: File.join(Dir.home, ".cache", "fizzy", "ruby")))
    # @param storage_faraday [#call, nil] opt-in transport for the one-call
    #   upload's storage PUT ({Services::UploadsExtensions#upload}): called
    #   with that PUT's own Faraday::Connection, after the SDK's Net::HTTP
    #   adapter, to replace it. By default the PUT runs on the SDK's own
    #   Net::HTTP and nothing of +faraday:+ (adapter, middleware, TLS) or of
    #   an executor reaches it. What an adapter given here does (add a
    #   credential, log the signed URL, follow a redirect) is the app's: it
    #   is handed the bare PUT and the signed URL.
    #   Works with +executor:+ too.
    # @raise [UsageError] when executor does not respond to #call, or is given with faraday: or cache:
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil, executor: nil,
      cache: nil, storage_faraday: nil)
      raise ArgumentError, "provide either token_provider or auth_strategy, not both" if token_provider && auth_strategy
      if executor
        Executor.check!(executor, faraday: faraday)
      elsif !token_provider && !auth_strategy
        raise ArgumentError, "provide token_provider or auth_strategy"
      end

      raise UsageError.new("executor: and cache: cannot be combined", \
        hint: "cache: is the default stack's ETag store; a client with an app executor leaves caching to the " \
              "executor, which reads each call's Fizzy::CachePolicy.") if executor && cache

      @config = config
      @hooks = hooks || NoopHooks.new
      @executor = executor
      @http = Http.new(config: config, token_provider: token_provider, auth_strategy: auth_strategy, hooks: @hooks,
        faraday: faraday, executor: executor, cache: cache, storage_faraday: storage_faraday)
      @services = {}
      @mutex = Mutex.new
      # The probe a keyed create sends after a lost response while the
      # origin's support for Idempotency-Key is unknown (README, "Probe on
      # ambiguity"): one GetMyIdentity through the generated method. Never
      # under an app executor, whose retries are its own.
      @http.idempotency_probe = -> { identity.me(request_options: RequestOptions.new(freshness: :omit)) } \
        unless executor
    end

    # The client's read-your-writes tokens (README, "Read-your-writes
    # tokens"), for traffic the SDK does not send: an app's own networking, a
    # WebView, a CLI carrying a token across processes.
    # @return [FreshAfterJar] +tokens+, +absorb(token)+, +clear+
    def fresh_after
      @http.fresh_after
    end

    # Whether upload progress ({RequestBody} +on_progress+) is reported on
    # this client: always on the default stack, and on an app executor only
    # when it declares +supports_upload_progress?+. Show an indeterminate
    # state when false; the SDK never depends on progress firing.
    # @return [Boolean]
    def supports_upload_progress?
      @executor ? Executor.supports_upload_progress?(@executor) : true
    end

    # @api private
    # Returns the HTTP client for making requests.
    # @return [Http]
    attr_reader :http

    # @api private
    # Returns the observability hooks.
    # @return [Hooks]
    attr_reader :hooks

    # Performs a GET request.
    # @param path [String] URL path
    # @param params [Hash] query parameters
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def get(path, params: {}, operation: nil, request_options: nil)
      @http.get(path, params: params, operation: operation, request_options: request_options)
    end

    # Performs a POST request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior (true for idempotent POSTs)
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      @http.post(path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a PUT request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def put(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      @http.put(path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a PATCH request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def patch(path, body: nil, retryable: nil, operation: nil, request_options: nil)
      @http.patch(path, body: body, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a DELETE request.
    # @param path [String] URL path
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def delete(path, retryable: nil, operation: nil, request_options: nil)
      @http.delete(path, retryable: retryable, operation: operation, request_options: request_options)
    end

    # Performs a POST request with raw binary data.
    # Used for file uploads.
    # @param path [String] URL path
    # @param body [String, IO, RequestBody] raw binary data; a {RequestBody} is
    #   read as it is sent, reporting progress when it has +on_progress+
    # @param content_type [String] MIME content type
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post_raw(path, body:, content_type:, operation: nil, request_options: nil)
      @http.post_raw(path, body: body, content_type: content_type, operation: operation, request_options: request_options)
    end

    # Fetches all pages of a paginated resource.
    # @param path [String] URL path
    # @param params [Hash] query parameters
    # @yield [Hash] each item from the response
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Enumerator] if no block given
    def paginate(path, params: {}, operation: nil, request_options: nil, &)
      @http.paginate(path, params: params, operation: operation, request_options: request_options, &)
    end

    # Reads one page of a paginated resource with exactly one request (README,
    # "Single-page reads").
    # @param path [String] URL path of the first page
    # @param params [Hash] query parameters of the first request
    # @param continuation [String, nil] a previous page's +next+; nil or empty reads the first page
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Page]
    def read_page(path, params: {}, continuation: nil, operation: nil, request_options: nil)
      @http.read_page(path, params: params, continuation: continuation, operation: operation,
        request_options: request_options)
    end

    # Resolves a Fizzy URL from outside the program (a pasted card link, a
    # notification's target, a +url+ in a response) to the modeled read it
    # addresses in +account_id+ (spec/url-resolution.md). Offline and pure: it
    # sends nothing and calls no hook, and it never guesses from a path's shape.
    #
    # URLs on the base URL's origin resolve, and on every origin of its family:
    # a client on hosted Fizzy (https://fizzy.do or https://app.fizzy.do)
    # accepts both. A self-hosted, staging or local Fizzy's other origins are
    # passed in +origins:+.
    #
    # @example
    #   resolved = client.resolve_url("https://app.fizzy.do/1234567/cards/42", account_id: "1234567")
    #   if resolved.resource? && resolved.resource.kind == :card
    #     client.cards.get(account_id: resolved.account_id, **resolved.resource.params)
    #   end
    #
    # @param url [String] the URL, as received
    # @param account_id [String, Integer] the account whose URLs resolve; a URL
    #   in another account is +:other_account+
    # @param origins [Enumerable<String>, String, nil] further origins whose URLs
    #   count as this client's Fizzy: each a scheme and an authority with no
    #   path, using https unless its host is localhost (+localhost+, a
    #   +.localhost+ name, +127.0.0.1+)
    # @return [ResolvedUrl] every outcome is a value
    # @raise [UsageError] for a malformed origin, before +url+ is read
    def resolve_url(url, account_id:, origins: nil)
      UrlResolver.resolve(url, base_url: config.base_url, account_id: account_id.to_s, origins: origins)
    end

    # @!group Services

    # @return [Services::IdentityService]
    def identity
      service(:identity) { Services::IdentityService.new(self) }
    end

    # @return [Services::BoardsService]
    def boards
      service(:boards) { Services::BoardsService.new(self) }
    end

    # @return [Services::ColumnsService]
    def columns
      service(:columns) { Services::ColumnsService.new(self) }
    end

    # @return [Services::CardsService]
    def cards
      service(:cards) { Services::CardsService.new(self) }
    end

    # @return [Services::CommentsService]
    def comments
      service(:comments) { Services::CommentsService.new(self) }
    end

    # @return [Services::StepsService]
    def steps
      service(:steps) { Services::StepsService.new(self) }
    end

    # @return [Services::ReactionsService]
    def reactions
      service(:reactions) { Services::ReactionsService.new(self) }
    end

    # @return [Services::NotificationsService]
    def notifications
      service(:notifications) { Services::NotificationsService.new(self) }
    end

    # @return [Services::TagsService]
    def tags
      service(:tags) { Services::TagsService.new(self) }
    end

    # @return [Services::UsersService]
    def users
      service(:users) { Services::UsersService.new(self) }
    end

    # @return [Services::PinsService]
    def pins
      service(:pins) { Services::PinsService.new(self) }
    end

    # @return [Services::UploadsService]
    def uploads
      service(:uploads) { Services::UploadsService.new(self) }
    end

    # @return [Services::WebhooksService]
    def webhooks
      service(:webhooks) { Services::WebhooksService.new(self) }
    end

    # @return [Services::SessionsService]
    def sessions
      service(:sessions) { Services::SessionsService.new(self) }
    end

    # @return [Services::DevicesService]
    def devices
      service(:devices) { Services::DevicesService.new(self) }
    end

    # @return [Services::MiscellaneousService]
    def miscellaneous
      service(:miscellaneous) { Services::MiscellaneousService.new(self) }
    end

    # @!endgroup

    private

    def service(name)
      @mutex.synchronize do
        @services[name] ||= yield
      end
    end
  end
end
