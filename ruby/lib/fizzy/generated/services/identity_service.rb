# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Identity operations
    #
    # @generated from OpenAPI spec
    class IdentityService < BaseService

      # me operation
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def me(request_options: nil)
        with_operation(service: "identity", operation: "GetMyIdentity", is_mutation: false) do |operation|
          http_get("/my/identity.json", operation: operation, request_options: request_options).json
        end
      end

      # Sets the caller's time zone. The name isn't validated: one that ActiveSupport::TimeZone doesn't recognize is stored, succeeds with 204, and reads back as UTC.
      # @param account_id [String] account id ID
      # @param timezone_name [String] An IANA or Rails time zone name, such as "America/Chicago" or "Central Time (US & Canada)".
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def update_timezone(account_id:, timezone_name:, request_options: nil)
        with_operation(service: "identity", operation: "UpdateMyTimezone", is_mutation: true, resource_id: account_id) do |operation|
          http_patch("/#{path_param(account_id)}/my/timezone.json", body: compact_params(timezone_name: timezone_name), operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
