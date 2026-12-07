# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Comments operations
    #
    # @generated from OpenAPI spec
    class CommentsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, card_number:)
        wrap_paginated(service: "comments", operation: "ListComments", is_mutation: false, resource_id: card_number) do
          paginate("/#{account_id}/cards/#{card_number}/comments.json")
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
      # @param card_number [Integer] card number ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, card_number:, continuation: nil)
        with_operation(service: "comments", operation: "ListComments", is_mutation: false, resource_id: card_number) do
          read_page("/#{account_id}/cards/#{card_number}/comments.json", continuation: continuation)
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param body [String] body
      # @param created_at [String, nil] created at (RFC3339 (e.g., 2024-12-15T09:00:00Z))
      # @return [Hash] response data
      def create(account_id:, card_number:, body:, created_at: nil)
        with_operation(service: "comments", operation: "CreateComment", is_mutation: true, resource_id: card_number) do
          http_post("/#{account_id}/cards/#{card_number}/comments.json", body: compact_params(body: body, created_at: created_at)).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param comment_id [String] comment id ID
      # @return [Hash] response data
      def get(account_id:, card_number:, comment_id:)
        with_operation(service: "comments", operation: "GetComment", is_mutation: false, resource_id: comment_id) do
          http_get("/#{account_id}/cards/#{card_number}/comments/#{comment_id}").json
        end
      end

      # update operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param comment_id [String] comment id ID
      # @param body [String] body
      # @return [Hash] response data
      def update(account_id:, card_number:, comment_id:, body:)
        with_operation(service: "comments", operation: "UpdateComment", is_mutation: true, resource_id: comment_id) do
          http_patch("/#{account_id}/cards/#{card_number}/comments/#{comment_id}", body: compact_params(body: body)).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] card number ID
      # @param comment_id [String] comment id ID
      # @return [void]
      def delete(account_id:, card_number:, comment_id:)
        with_operation(service: "comments", operation: "DeleteComment", is_mutation: true, resource_id: comment_id) do
          http_delete("/#{account_id}/cards/#{card_number}/comments/#{comment_id}")
          nil
        end
      end
    end
  end
end
