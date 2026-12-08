# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Uploads operations
    #
    # @generated from OpenAPI spec
    class UploadsService < BaseService

      # create_direct operation
      # @param account_id [String] account id ID
      # @param blob [Hash] blob
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_direct(account_id:, blob:, request_options: nil)
        with_operation(service: "uploads", operation: "CreateDirectUpload", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/rails/active_storage/direct_uploads", body: compact_params(blob: blob), operation: operation, request_options: request_options).json
        end
      end
    end
  end
end
