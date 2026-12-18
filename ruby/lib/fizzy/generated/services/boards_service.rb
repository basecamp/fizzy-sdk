# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Boards operations
    #
    # @generated from OpenAPI spec
    class BoardsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, request_options: nil)
        wrap_paginated(service: "boards", operation: "ListBoards", is_mutation: false, resource_id: account_id) do |operation|
          paginate("/#{path_param(account_id)}/boards.json", operation: operation, request_options: request_options)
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
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, continuation: nil, request_options: nil)
        with_operation(service: "boards", operation: "ListBoards", is_mutation: false, resource_id: account_id) do |operation|
          read_page("/#{path_param(account_id)}/boards.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param name [String] name
      # @param all_access [Boolean, nil] all access
      # @param auto_postpone_period_in_days [Integer, nil] Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365; any other value is rejected with 422.
      # @param public_description [String, nil] public description
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, name:, all_access: nil, auto_postpone_period_in_days: nil, public_description: nil, request_options: nil)
        with_operation(service: "boards", operation: "CreateBoard", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/boards.json", body: compact_params(name: name, all_access: all_access, auto_postpone_period_in_days: auto_postpone_period_in_days, public_description: public_description), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, board_id:, request_options: nil)
        with_operation(service: "boards", operation: "GetBoard", is_mutation: false, resource_id: board_id) do |operation|
          http_get("/#{path_param(account_id)}/boards/#{path_param(board_id)}", operation: operation, request_options: request_options).json
        end
      end

      # Updates a board. Send at least one of name, all_access, auto_postpone_period_in_days or public_description: a body without any of them (including one carrying only user_ids) is a 400.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param name [String, nil] name
      # @param all_access [Boolean, nil] all access
      # @param auto_postpone_period_in_days [Integer, nil] Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365; any other value is rejected with 422.
      # @param public_description [String, nil] Rich text (HTML). Omit it to leave the description as it is; "" clears it.
      # @param user_ids [Array, nil] Replaces the membership of a board whose all_access is false (after this update's all_access, if sent, applies): the users listed are granted access and every current member not listed loses it, the caller included, in which case the reply is a 204 with no board. On a board whose access is open to everyone (all_access true), it revokes nobody: every active user keeps access and the list changes nothing. Ids that aren't active users of the account are ignored. Omit it to leave access unchanged. It can't be sent alone (see the operation).
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      #
      # Returns no board (nil) when the update removes the caller's own access to the board: Fizzy answers that with a 204 and no body.
      # @return [Hash, nil] response data, or nil on that 204
      def update(account_id:, board_id:, name: nil, all_access: nil, auto_postpone_period_in_days: nil, public_description: nil, user_ids: nil, request_options: nil)
        with_operation(service: "boards", operation: "UpdateBoard", is_mutation: true, resource_id: board_id) do |operation|
          response = http_patch("/#{path_param(account_id)}/boards/#{path_param(board_id)}", body: compact_params(name: name, all_access: all_access, auto_postpone_period_in_days: auto_postpone_period_in_days, public_description: public_description, user_ids: user_ids), operation: operation, request_options: request_options)
          response.status == 204 ? nil : response.json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, board_id:, request_options: nil)
        with_operation(service: "boards", operation: "DeleteBoard", is_mutation: true, resource_id: board_id) do |operation|
          http_delete("/#{path_param(account_id)}/boards/#{path_param(board_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # list_board_accesses operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param page [Integer, nil] page
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def list_board_accesses(account_id:, board_id:, page: nil, request_options: nil)
        with_operation(service: "boards", operation: "ListBoardAccesses", is_mutation: false, resource_id: board_id) do |operation|
          http_get("/#{path_param(account_id)}/boards/#{path_param(board_id)}/accesses.json", params: compact_params(page: page), operation: operation, request_options: request_options).json
        end
      end

      # publish_board operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def publish_board(account_id:, board_id:, request_options: nil)
        with_operation(service: "boards", operation: "PublishBoard", is_mutation: true, resource_id: board_id) do |operation|
          http_post("/#{path_param(account_id)}/boards/#{path_param(board_id)}/publication.json", retryable: true, operation: operation, request_options: request_options).json
        end
      end

      # unpublish_board operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def unpublish_board(account_id:, board_id:, request_options: nil)
        with_operation(service: "boards", operation: "UnpublishBoard", is_mutation: true, resource_id: board_id) do |operation|
          http_delete("/#{path_param(account_id)}/boards/#{path_param(board_id)}/publication.json", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
