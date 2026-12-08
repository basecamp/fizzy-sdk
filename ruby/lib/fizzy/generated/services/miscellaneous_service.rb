# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Miscellaneous operations
    #
    # @generated from OpenAPI spec
    class MiscellaneousService < BaseService

      # list_access_tokens operation
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list_access_tokens(request_options: nil)
        with_operation(service: "miscellaneous", operation: "ListAccessTokens", is_mutation: false) do |operation|
          http_get("/my/access_tokens.json", operation: operation, request_options: request_options).json
        end
      end

      # create_access_token operation
      # @param description [String] description
      # @param permission [String] permission
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_access_token(description:, permission:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "CreateAccessToken", is_mutation: true) do |operation|
          http_post("/my/access_tokens.json", body: compact_params(description: description, permission: permission), operation: operation, request_options: request_options).json
        end
      end

      # delete_access_token operation
      # @param access_token_id [String] access token id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_access_token(access_token_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "DeleteAccessToken", is_mutation: true, resource_id: access_token_id) do |operation|
          http_delete("/my/access_tokens/#{path_param(access_token_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # update_account_entropy operation
      # @param account_id [String] account id ID
      # @param auto_postpone_period_in_days [Integer] Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365 (Entropy::AUTO_POSTPONE_PERIODS_IN_DAYS); any other value is rejected with 422. Required: an empty body is a 400.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update_account_entropy(account_id:, auto_postpone_period_in_days:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateAccountEntropy", is_mutation: true, resource_id: account_id) do |operation|
          http_put("/#{path_param(account_id)}/account/entropy.json", body: compact_params(auto_postpone_period_in_days: auto_postpone_period_in_days), operation: operation, request_options: request_options).json
        end
      end

      # create_account_export operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_account_export(account_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "CreateAccountExport", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/account/exports.json", operation: operation, request_options: request_options).json
        end
      end

      # get_account_export operation
      # @param account_id [String] account id ID
      # @param export_id [String] export id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get_account_export(account_id:, export_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "GetAccountExport", is_mutation: false, resource_id: export_id) do |operation|
          http_get("/#{path_param(account_id)}/account/exports/#{path_param(export_id)}", operation: operation, request_options: request_options).json
        end
      end

      # get_join_code operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get_join_code(account_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "GetJoinCode", is_mutation: false, resource_id: account_id) do |operation|
          http_get("/#{path_param(account_id)}/account/join_code.json", operation: operation, request_options: request_options).json
        end
      end

      # update_join_code operation
      # @param account_id [String] account id ID
      # @param usage_limit [Integer] How many times the join code can be redeemed, up to 10,000,000,000. Required: an empty body is a 400.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_join_code(account_id:, usage_limit:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateJoinCode", is_mutation: true, resource_id: account_id) do |operation|
          http_patch("/#{path_param(account_id)}/account/join_code.json", body: compact_params(usage_limit: usage_limit), operation: operation, request_options: request_options)
          nil
        end
      end

      # Replaces the join code with a newly generated one and resets its usage count. Each call mints a different code and invalidates the previous one, so a retry invalidates the code the first call issued: not idempotent.
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def reset_join_code(account_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "ResetJoinCode", is_mutation: true, resource_id: account_id) do |operation|
          http_delete("/#{path_param(account_id)}/account/join_code.json", retryable: false, operation: operation, request_options: request_options)
          nil
        end
      end

      # get_account_settings operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get_account_settings(account_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "GetAccountSettings", is_mutation: false, resource_id: account_id) do |operation|
          http_get("/#{path_param(account_id)}/account/settings.json", operation: operation, request_options: request_options).json
        end
      end

      # update_account_settings operation
      # @param account_id [String] account id ID
      # @param name [String] The account name. Required: the controller expects an `account` object, so an empty body is a 400.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_account_settings(account_id:, name:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateAccountSettings", is_mutation: true, resource_id: account_id) do |operation|
          http_patch("/#{path_param(account_id)}/account/settings.json", body: compact_params(name: name), operation: operation, request_options: request_options)
          nil
        end
      end

      # update_board_entropy operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param auto_postpone_period_in_days [Integer] Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365 (Entropy::AUTO_POSTPONE_PERIODS_IN_DAYS); any other value is rejected with 422. Required: an empty body is a 400.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update_board_entropy(account_id:, board_id:, auto_postpone_period_in_days:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateBoardEntropy", is_mutation: true, resource_id: board_id) do |operation|
          http_put("/#{path_param(account_id)}/boards/#{path_param(board_id)}/entropy.json", body: compact_params(auto_postpone_period_in_days: auto_postpone_period_in_days), operation: operation, request_options: request_options).json
        end
      end

      # update_board_involvement operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param involvement [String] The caller's involvement with the board: "access_only" or "watching" (Access#involvement). Required: the controller assigns it unconditionally.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_board_involvement(account_id:, board_id:, involvement:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateBoardInvolvement", is_mutation: true, resource_id: board_id) do |operation|
          http_patch("/#{path_param(account_id)}/boards/#{path_param(board_id)}/involvement.json", body: compact_params(involvement: involvement), operation: operation, request_options: request_options)
          nil
        end
      end

      # Marks the caller's notification for the card read. When the caller has no notification for the card, the call succeeds without changing anything.
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def mark_card_read(account_id:, card_number:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "MarkCardRead", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/reading.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # Marks the caller's notification for the card unread. When the caller has no notification for the card, the call succeeds without changing anything.
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def mark_card_unread(account_id:, card_number:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "MarkCardUnread", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/reading.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # Swaps the column with its left neighbor. Each call moves it again, so it is not idempotent; at the leftmost edge there is no neighbor and the call succeeds without changing anything.
      # @param account_id [String] account id ID
      # @param column_id [String] column id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def move_column_left(account_id:, column_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "MoveColumnLeft", is_mutation: true, resource_id: column_id) do |operation|
          http_post("/#{path_param(account_id)}/columns/#{path_param(column_id)}/left_position.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # Swaps the column with its right neighbor. Each call moves it again, so it is not idempotent; at the rightmost edge there is no neighbor and the call succeeds without changing anything.
      # @param account_id [String] account id ID
      # @param column_id [String] column id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def move_column_right(account_id:, column_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "MoveColumnRight", is_mutation: true, resource_id: column_id) do |operation|
          http_post("/#{path_param(account_id)}/columns/#{path_param(column_id)}/right_position.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # get_notification_settings operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get_notification_settings(account_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "GetNotificationSettings", is_mutation: false, resource_id: account_id) do |operation|
          http_get("/#{path_param(account_id)}/notifications/settings.json", operation: operation, request_options: request_options).json
        end
      end

      # update_notification_settings operation
      # @param account_id [String] account id ID
      # @param bundle_email_frequency [String] "never", "every_few_hours", "daily" or "weekly" (User::Settings#bundle_email_frequency). Required: an empty body is a 400.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_notification_settings(account_id:, bundle_email_frequency:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateNotificationSettings", is_mutation: true, resource_id: account_id) do |operation|
          http_patch("/#{path_param(account_id)}/notifications/settings.json", body: compact_params(bundle_email_frequency: bundle_email_frequency), operation: operation, request_options: request_options)
          nil
        end
      end

      # delete_user_avatar operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_user_avatar(account_id:, user_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "DeleteUserAvatar", is_mutation: true, resource_id: user_id) do |operation|
          http_delete("/#{path_param(account_id)}/users/#{path_param(user_id)}/avatar", operation: operation, request_options: request_options)
          nil
        end
      end

      # create_push_subscription operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param endpoint [String] endpoint
      # @param p256dh_key [String] p256dh key
      # @param auth_key [String] auth key
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def create_push_subscription(account_id:, user_id:, endpoint:, p256dh_key:, auth_key:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "CreatePushSubscription", is_mutation: true, resource_id: user_id) do |operation|
          http_post("/#{path_param(account_id)}/users/#{path_param(user_id)}/push_subscriptions.json", body: compact_params(endpoint: endpoint, p256dh_key: p256dh_key, auth_key: auth_key), operation: operation, request_options: request_options)
          nil
        end
      end

      # delete_push_subscription operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param push_subscription_id [String] push subscription id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_push_subscription(account_id:, user_id:, push_subscription_id:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "DeletePushSubscription", is_mutation: true, resource_id: push_subscription_id) do |operation|
          http_delete("/#{path_param(account_id)}/users/#{path_param(user_id)}/push_subscriptions/#{path_param(push_subscription_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # update_user_role operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param role [String] "member" or "admin". Any other value, including "owner", sets the role to "member" (Users::RolesController#role_params), so a typo demotes.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_user_role(account_id:, user_id:, role:, request_options: nil)
        with_operation(service: "miscellaneous", operation: "UpdateUserRole", is_mutation: true, resource_id: user_id) do |operation|
          http_patch("/#{path_param(account_id)}/users/#{path_param(user_id)}/role.json", body: compact_params(role: role), operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
