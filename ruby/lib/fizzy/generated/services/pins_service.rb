# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Pins operations
    #
    # @generated from OpenAPI spec
    class PinsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list(account_id:, request_options: nil)
        with_operation(service: "pins", operation: "ListPins", is_mutation: false, resource_id: account_id) do |operation|
          http_get("/#{path_param(account_id)}/my/pins.json", operation: operation, request_options: request_options).json
        end
      end
    end
  end
end
