# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Notifications operations
    #
    # @generated from OpenAPI spec
    class NotificationsService < BaseService

      # Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only.
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, request_options: nil)
        wrap_paginated(service: "notifications", operation: "ListNotifications", is_mutation: false, resource_id: account_id) do |operation|
          paginate("/#{path_param(account_id)}/notifications.json", operation: operation, request_options: request_options)
        end
      end

      # Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only.
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, continuation: nil, request_options: nil)
        with_operation(service: "notifications", operation: "ListNotifications", is_mutation: false, resource_id: account_id) do |operation|
          read_page("/#{path_param(account_id)}/notifications.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # Marks every unread notification of the caller read. It takes no selection.
      # @param account_id [String] account id ID
      # @param notification_ids [Array, nil] Ignored: Notifications::BulkReadingsController reads no ids and marks every unread notification read whatever this holds.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def bulk_read(account_id:, notification_ids: nil, request_options: nil)
        with_operation(service: "notifications", operation: "BulkReadNotifications", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/notifications/bulk_reading.json", body: compact_params(notification_ids: notification_ids), operation: operation, request_options: request_options)
          nil
        end
      end

      # tray operation
      # @param account_id [String] account id ID
      # @param include_read [Boolean, nil] include read
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def tray(account_id:, include_read: nil, request_options: nil)
        with_operation(service: "notifications", operation: "GetNotificationTray", is_mutation: false, resource_id: account_id) do |operation|
          http_get("/#{path_param(account_id)}/notifications/tray.json", params: compact_params(include_read: include_read), operation: operation, request_options: request_options).json
        end
      end

      # read operation
      # @param account_id [String] account id ID
      # @param notification_id [String] notification id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def read(account_id:, notification_id:, request_options: nil)
        with_operation(service: "notifications", operation: "ReadNotification", is_mutation: true, resource_id: notification_id) do |operation|
          http_post("/#{path_param(account_id)}/notifications/#{path_param(notification_id)}/reading.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # unread operation
      # @param account_id [String] account id ID
      # @param notification_id [String] notification id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def unread(account_id:, notification_id:, request_options: nil)
        with_operation(service: "notifications", operation: "UnreadNotification", is_mutation: true, resource_id: notification_id) do |operation|
          http_delete("/#{path_param(account_id)}/notifications/#{path_param(notification_id)}/reading.json", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
