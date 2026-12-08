# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Columns operations
    #
    # @generated from OpenAPI spec
    class ColumnsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list(account_id:, board_id:, request_options: nil)
        with_operation(service: "columns", operation: "ListColumns", is_mutation: false, resource_id: board_id) do |operation|
          http_get("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns.json", operation: operation, request_options: request_options).json
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param name [String] name
      # @param color [String, nil] The column color, as its CSS value: "var(--color-card-default)" (Blue), "var(--color-card-1)" (Gray), "var(--color-card-2)" (Tan), "var(--color-card-3)" (Yellow), "var(--color-card-4)" (Lime), "var(--color-card-5)" (Aqua), "var(--color-card-6)" (Violet), "var(--color-card-7)" (Purple) or "var(--color-card-8)" (Pink) (Color::COLORS). Any other value is stored but reads back as Blue.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, board_id:, name:, color: nil, request_options: nil)
        with_operation(service: "columns", operation: "CreateColumn", is_mutation: true, resource_id: board_id) do |operation|
          http_post("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns.json", body: compact_params(name: name, color: color), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param column_id [String] column id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, board_id:, column_id:, request_options: nil)
        with_operation(service: "columns", operation: "GetColumn", is_mutation: false, resource_id: column_id) do |operation|
          http_get("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/#{path_param(column_id)}", operation: operation, request_options: request_options).json
        end
      end

      # Updates a column. Send at least one of name or color: the controller expects a `column` object, so an empty body is a 400.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param column_id [String] column id ID
      # @param name [String, nil] name
      # @param color [String, nil] The column color, as its CSS value: "var(--color-card-default)" (Blue), "var(--color-card-1)" (Gray), "var(--color-card-2)" (Tan), "var(--color-card-3)" (Yellow), "var(--color-card-4)" (Lime), "var(--color-card-5)" (Aqua), "var(--color-card-6)" (Violet), "var(--color-card-7)" (Purple) or "var(--color-card-8)" (Pink) (Color::COLORS). Any other value is stored but reads back as Blue.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, board_id:, column_id:, name: nil, color: nil, request_options: nil)
        with_operation(service: "columns", operation: "UpdateColumn", is_mutation: true, resource_id: column_id) do |operation|
          http_patch("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/#{path_param(column_id)}", body: compact_params(name: name, color: color), operation: operation, request_options: request_options).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param column_id [String] column id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, board_id:, column_id:, request_options: nil)
        with_operation(service: "columns", operation: "DeleteColumn", is_mutation: true, resource_id: column_id) do |operation|
          http_delete("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/#{path_param(column_id)}", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
