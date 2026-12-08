# frozen_string_literal: true

module Fizzy
  # Main client for the Fizzy API.
  #
  # Client holds shared resources and provides service accessors for all
  # 15 Fizzy services. The services are available directly on the Client and
  # take +account_id:+ on each call; {#for_account} returns an {AccountClient}
  # for account-scoped acts such as URL resolution.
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
    #   per execute. Cannot be combined with +faraday:+, which belongs to the
    #   default stack ({DefaultExecutor}).
    # @raise [UsageError] when executor does not respond to #call, or is given with faraday:
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil, executor: nil)
      raise ArgumentError, "provide either token_provider or auth_strategy, not both" if token_provider && auth_strategy
      if executor
        Executor.check!(executor, faraday: faraday)
      elsif !token_provider && !auth_strategy
        raise ArgumentError, "provide token_provider or auth_strategy"
      end

      @config = config
      @hooks = hooks || NoopHooks.new
      @executor = executor
      @http = Http.new(config: config, token_provider: token_provider, auth_strategy: auth_strategy, hooks: @hooks,
        faraday: faraday, executor: executor)
      @services = {}
      @mutex = Mutex.new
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

    # Returns a client bound to one account, for account-scoped acts such as
    # {AccountClient#resolve_url}. The services stay here and take
    # +account_id:+ on each call.
    # @param account_id [String, Integer] the account id
    # @return [AccountClient]
    def for_account(account_id)
      AccountClient.new(client: self, account_id: account_id)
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
