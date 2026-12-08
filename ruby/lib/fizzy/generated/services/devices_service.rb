# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Devices operations
    #
    # @generated from OpenAPI spec
    class DevicesService < BaseService

      # register operation
      # @param account_id [String] account id ID
      # @param token [String] token
      # @param platform [String] platform
      # @param name [String, nil] name
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def register(account_id:, token:, platform:, name: nil, request_options: nil)
        with_operation(service: "devices", operation: "RegisterDevice", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/devices", body: compact_params(token: token, platform: platform, name: name), operation: operation, request_options: request_options)
          nil
        end
      end

      # unregister operation
      # @param account_id [String] account id ID
      # @param device_token [String] device token ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def unregister(account_id:, device_token:, request_options: nil)
        with_operation(service: "devices", operation: "UnregisterDevice", is_mutation: true, resource_id: device_token) do |operation|
          http_delete("/#{path_param(account_id)}/devices/#{path_param(device_token)}", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
