# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Reactions operations
    #
    # @generated from OpenAPI spec
    class ReactionsService < BaseService

      # list_for_comment operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list_for_comment(account_id:, card_number:, comment_id:, request_options: nil)
        with_operation(service: "reactions", operation: "ListCommentReactions", is_mutation: false, resource_id: comment_id) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}/reactions.json", operation: operation, request_options: request_options).json
        end
      end

      # create_for_comment operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param content [String] content
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_for_comment(account_id:, card_number:, comment_id:, content:, request_options: nil)
        with_operation(service: "reactions", operation: "CreateCommentReaction", is_mutation: true, resource_id: comment_id) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}/reactions.json", body: compact_params(content: content), operation: operation, request_options: request_options).json
        end
      end

      # delete_for_comment operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param reaction_id [String] reaction id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_for_comment(account_id:, card_number:, comment_id:, reaction_id:, request_options: nil)
        with_operation(service: "reactions", operation: "DeleteCommentReaction", is_mutation: true, resource_id: reaction_id) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}/reactions/#{path_param(reaction_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # list_for_card operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list_for_card(account_id:, card_number:, request_options: nil)
        with_operation(service: "reactions", operation: "ListCardReactions", is_mutation: false, resource_id: card_number) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}/reactions.json", operation: operation, request_options: request_options).json
        end
      end

      # create_for_card operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param content [String] content
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_for_card(account_id:, card_number:, content:, request_options: nil)
        with_operation(service: "reactions", operation: "CreateCardReaction", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/reactions.json", body: compact_params(content: content), operation: operation, request_options: request_options).json
        end
      end

      # delete_for_card operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
      # @param reaction_id [String] reaction id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_for_card(account_id:, card_number:, reaction_id:, request_options: nil)
        with_operation(service: "reactions", operation: "DeleteCardReaction", is_mutation: true, resource_id: reaction_id) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/reactions/#{path_param(reaction_id)}", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
