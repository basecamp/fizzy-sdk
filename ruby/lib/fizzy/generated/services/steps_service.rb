# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Steps operations
    #
    # @generated from OpenAPI spec
    class StepsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list(account_id:, card_number:, request_options: nil)
        with_operation(service: "steps", operation: "ListSteps", is_mutation: false, resource_id: card_number) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}/steps.json", operation: operation, request_options: request_options).json
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param content [String] content
      # @param completed [Boolean, nil] completed
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, card_number:, content:, completed: nil, request_options: nil)
        with_operation(service: "steps", operation: "CreateStep", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/steps.json", body: compact_params(content: content, completed: completed), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param step_id [String] step id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, card_number:, step_id:, request_options: nil)
        with_operation(service: "steps", operation: "GetStep", is_mutation: false, resource_id: step_id) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}/steps/#{path_param(step_id)}", operation: operation, request_options: request_options).json
        end
      end

      # Updates a step. Send at least one of content or completed: an empty body is a 400.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param step_id [String] step id ID
      # @param content [String, nil] content
      # @param completed [Boolean, nil] completed
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, card_number:, step_id:, content: nil, completed: nil, request_options: nil)
        with_operation(service: "steps", operation: "UpdateStep", is_mutation: true, resource_id: step_id) do |operation|
          http_patch("/#{path_param(account_id)}/cards/#{path_param(card_number)}/steps/#{path_param(step_id)}", body: compact_params(content: content, completed: completed), operation: operation, request_options: request_options).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param step_id [String] step id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, card_number:, step_id:, request_options: nil)
        with_operation(service: "steps", operation: "DeleteStep", is_mutation: true, resource_id: step_id) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/steps/#{path_param(step_id)}", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
