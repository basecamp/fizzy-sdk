# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Comments operations
    #
    # @generated from OpenAPI spec
    class CommentsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, card_number:, request_options: nil)
        wrap_paginated(service: "comments", operation: "ListComments", is_mutation: false, resource_id: card_number) do |operation|
          paginate("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments.json", operation: operation, request_options: request_options)
        end
      end

      # list operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, card_number:, continuation: nil, request_options: nil)
        with_operation(service: "comments", operation: "ListComments", is_mutation: false, resource_id: card_number) do |operation|
          read_page("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param body [String] body
      # @param created_at [String, nil] created at (RFC3339 (e.g., 2024-12-15T09:00:00Z))
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, card_number:, body:, created_at: nil, request_options: nil)
        with_operation(service: "comments", operation: "CreateComment", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments.json", body: compact_params(body: body, created_at: created_at), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, card_number:, comment_id:, request_options: nil)
        with_operation(service: "comments", operation: "GetComment", is_mutation: false, resource_id: comment_id) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}", operation: operation, request_options: request_options).json
        end
      end

      # update operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param body [String] body
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, card_number:, comment_id:, body:, request_options: nil)
        with_operation(service: "comments", operation: "UpdateComment", is_mutation: true, resource_id: comment_id) do |operation|
          http_patch("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}", body: compact_params(body: body), operation: operation, request_options: request_options).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param comment_id [String] comment id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, card_number:, comment_id:, request_options: nil)
        with_operation(service: "comments", operation: "DeleteComment", is_mutation: true, resource_id: comment_id) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/comments/#{path_param(comment_id)}", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
