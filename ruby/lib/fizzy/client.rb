# frozen_string_literal: true

module Fizzy
  # Main client for the Fizzy API.
  #
  # Client holds shared resources and provides service accessors for all
  # 15 Fizzy services. Unlike Basecamp's Client -> AccountClient pattern,
  # Fizzy does not require an account ID -- all services are available
  # directly on the Client.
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
    def initialize(config:, token_provider: nil, auth_strategy: nil, hooks: nil, faraday: nil)
      raise ArgumentError, "provide either token_provider or auth_strategy, not both" if token_provider && auth_strategy
      raise ArgumentError, "provide token_provider or auth_strategy" if !token_provider && !auth_strategy

      @config = config
      @hooks = hooks || NoopHooks.new
      @http = Http.new(config: config, token_provider: token_provider, auth_strategy: auth_strategy, hooks: @hooks,
        faraday: faraday)
      @services = {}
      @mutex = Mutex.new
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
    def get(path, params: {}, request_options: nil)
      @http.get(path, params: params, request_options: request_options)
    end

    # Performs a POST request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior (true for idempotent POSTs)
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post(path, body: nil, retryable: nil, request_options: nil)
      @http.post(path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a PUT request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def put(path, body: nil, retryable: nil, request_options: nil)
      @http.put(path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a PATCH request.
    # @param path [String] URL path
    # @param body [Hash, nil] request body
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def patch(path, body: nil, retryable: nil, request_options: nil)
      @http.patch(path, body: body, retryable: retryable, request_options: request_options)
    end

    # Performs a DELETE request.
    # @param path [String] URL path
    # @param retryable [Boolean, nil] override retry behavior
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def delete(path, retryable: nil, request_options: nil)
      @http.delete(path, retryable: retryable, request_options: request_options)
    end

    # Performs a POST request with raw binary data.
    # Used for file uploads.
    # @param path [String] URL path
    # @param body [String, IO] raw binary data
    # @param content_type [String] MIME content type
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Response]
    def post_raw(path, body:, content_type:, request_options: nil)
      @http.post_raw(path, body: body, content_type: content_type, request_options: request_options)
    end

    # Fetches all pages of a paginated resource.
    # @param path [String] URL path
    # @param params [Hash] query parameters
    # @yield [Hash] each item from the response
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Enumerator] if no block given
    def paginate(path, params: {}, request_options: nil, &)
      @http.paginate(path, params: params, request_options: request_options, &)
    end

    # Reads one page of a paginated resource with exactly one request (README,
    # "Single-page reads").
    # @param path [String] URL path of the first page
    # @param params [Hash] query parameters of the first request
    # @param continuation [String, nil] a previous page's +next+; nil or empty reads the first page
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Page]
    def read_page(path, params: {}, continuation: nil, request_options: nil)
      @http.read_page(path, params: params, continuation: continuation, request_options: request_options)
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
