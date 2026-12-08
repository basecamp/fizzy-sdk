# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Webhooks operations
    #
    # @generated from OpenAPI spec
    class WebhooksService < BaseService

      # Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, board_id:, request_options: nil)
        wrap_paginated(service: "webhooks", operation: "ListWebhooks", is_mutation: false, resource_id: board_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks.json", operation: operation, request_options: request_options)
        end
      end

      # Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, board_id:, continuation: nil, request_options: nil)
        with_operation(service: "webhooks", operation: "ListWebhooks", is_mutation: false, resource_id: board_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param name [String] name
      # @param url [String] url
      # @param subscribed_actions [Array, nil] The events to deliver, from: "card_assigned", "card_closed", "card_postponed", "card_auto_postponed", "card_board_changed", "card_published", "card_reopened", "card_sent_back_to_triage", "card_triaged", "card_unassigned" and "comment_created". Unknown actions are dropped silently. A webhook created without any receives no deliveries.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, board_id:, name:, url:, subscribed_actions: nil, request_options: nil)
        with_operation(service: "webhooks", operation: "CreateWebhook", is_mutation: true, resource_id: board_id) do |operation|
          http_post("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks.json", body: compact_params(name: name, url: url, subscribed_actions: subscribed_actions), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, board_id:, webhook_id:, request_options: nil)
        with_operation(service: "webhooks", operation: "GetWebhook", is_mutation: false, resource_id: webhook_id) do |operation|
          http_get("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}", operation: operation, request_options: request_options).json
        end
      end

      # Updates a webhook's name or subscribed actions. Send at least one: an empty body is a 400. The URL can't change after creation; delete the webhook and create a new one.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param name [String, nil] name
      # @param subscribed_actions [Array, nil] The events to deliver, from: "card_assigned", "card_closed", "card_postponed", "card_auto_postponed", "card_board_changed", "card_published", "card_reopened", "card_sent_back_to_triage", "card_triaged", "card_unassigned" and "comment_created". Unknown actions are dropped silently. The list replaces the current subscription.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, board_id:, webhook_id:, name: nil, subscribed_actions: nil, request_options: nil)
        with_operation(service: "webhooks", operation: "UpdateWebhook", is_mutation: true, resource_id: webhook_id) do |operation|
          http_patch("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}", body: compact_params(name: name, subscribed_actions: subscribed_actions), operation: operation, request_options: request_options).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, board_id:, webhook_id:, request_options: nil)
        with_operation(service: "webhooks", operation: "DeleteWebhook", is_mutation: true, resource_id: webhook_id) do |operation|
          http_delete("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # activate operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def activate(account_id:, board_id:, webhook_id:, request_options: nil)
        with_operation(service: "webhooks", operation: "ActivateWebhook", is_mutation: true, resource_id: webhook_id) do |operation|
          http_post("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}/activation.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # list_webhook_deliveries operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_webhook_deliveries(account_id:, board_id:, webhook_id:, request_options: nil)
        wrap_paginated(service: "webhooks", operation: "ListWebhookDeliveries", is_mutation: false, resource_id: webhook_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}/deliveries.json", operation: operation, request_options: request_options)
        end
      end

      # list_webhook_deliveries operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param webhook_id [String] webhook id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_webhook_deliveries_page(account_id:, board_id:, webhook_id:, continuation: nil, request_options: nil)
        with_operation(service: "webhooks", operation: "ListWebhookDeliveries", is_mutation: false, resource_id: webhook_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/webhooks/#{path_param(webhook_id)}/deliveries.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end
    end
  end
end
