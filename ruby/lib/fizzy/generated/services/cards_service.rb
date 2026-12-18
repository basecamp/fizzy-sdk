# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Cards operations
    #
    # @generated from OpenAPI spec
    class CardsService < BaseService

      # list_activities operation
      # @param account_id [String] account id ID
      # @param creator_ids [Array, nil] creator ids
      # @param board_ids [Array, nil] board ids
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_activities(account_id:, creator_ids: nil, board_ids: nil, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListActivities", is_mutation: false, resource_id: account_id) do |operation|
          params = compact_params(creator_ids: creator_ids, board_ids: board_ids)
          paginate("/#{path_param(account_id)}/activities.json", params: params, operation: operation, request_options: request_options)
        end
      end

      # list_activities operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param creator_ids [Array, nil] creator ids
      # @param board_ids [Array, nil] board ids
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_activities_page(account_id:, creator_ids: nil, board_ids: nil, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListActivities", is_mutation: false, resource_id: account_id) do |operation|
          params = compact_params(creator_ids: creator_ids, board_ids: board_ids)
          read_page("/#{path_param(account_id)}/activities.json", params: params, continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # list_closed_cards operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_closed_cards(account_id:, board_id:, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListClosedCards", is_mutation: false, resource_id: board_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/closed.json", operation: operation, request_options: request_options)
        end
      end

      # list_closed_cards operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_closed_cards_page(account_id:, board_id:, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListClosedCards", is_mutation: false, resource_id: board_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/closed.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # list_postponed_cards operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_postponed_cards(account_id:, board_id:, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListPostponedCards", is_mutation: false, resource_id: board_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/not_now.json", operation: operation, request_options: request_options)
        end
      end

      # list_postponed_cards operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_postponed_cards_page(account_id:, board_id:, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListPostponedCards", is_mutation: false, resource_id: board_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/not_now.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # list_stream_cards operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_stream_cards(account_id:, board_id:, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListStreamCards", is_mutation: false, resource_id: board_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/stream.json", operation: operation, request_options: request_options)
        end
      end

      # list_stream_cards operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_stream_cards_page(account_id:, board_id:, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListStreamCards", is_mutation: false, resource_id: board_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/stream.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # list_column_cards operation
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param column_id [String] column id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list_column_cards(account_id:, board_id:, column_id:, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListColumnCards", is_mutation: false, resource_id: column_id) do |operation|
          paginate("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/#{path_param(column_id)}/cards.json", operation: operation, request_options: request_options)
        end
      end

      # list_column_cards operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param board_id [String] board id ID
      # @param column_id [String] column id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_column_cards_page(account_id:, board_id:, column_id:, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListColumnCards", is_mutation: false, resource_id: column_id) do |operation|
          read_page("/#{path_param(account_id)}/boards/#{path_param(board_id)}/columns/#{path_param(column_id)}/cards.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # list operation
      # @param account_id [String] account id ID
      # @param board_ids [Array, nil] board ids
      # @param tag_ids [Array, nil] tag ids
      # @param assignee_ids [Array, nil] assignee ids
      # @param creator_ids [Array, nil] creator ids
      # @param closer_ids [Array, nil] closer ids
      # @param card_ids [Array, nil] card ids
      # @param column_ids [Array, nil] column ids
      # @param indexed_by [String, nil] Which cards to list. Only published cards are ever listed. By default closed cards and cards postponed to Not Now are left out: "closed", closure or closer_ids brings closed cards in, "not_now" lists postponed ones, and naming cards in card_ids lifts both exclusions for those cards. Each index then selects among what remains. "all" (default): no further selection. "maybe": open, not-postponed cards awaiting triage (in no column). "stalled" and "postponing_soon": open, not-postponed cards of that kind, even where closure, closer_ids or card_ids would bring others in. "golden": golden cards. "closed": closed cards. "not_now": open cards postponed to Not Now, always most recently active first (sorted_by has no effect). "draft" lists nothing, since drafts are never listed. Any other value lists the same cards as "all".
      # @param sorted_by [String, nil] "latest" (default, most recently active first), "newest" or "oldest" (by creation). Any other value sorts as "latest".
      # @param assignment_status [String, nil] "unassigned" lists only cards with no assignee; any other value is ignored.
      # @param creation [String, nil] Created within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored.
      # @param closure [String, nil] Closed within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored.
      # @param terms [Array, nil] terms
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, board_ids: nil, tag_ids: nil, assignee_ids: nil, creator_ids: nil, closer_ids: nil, card_ids: nil, column_ids: nil, indexed_by: nil, sorted_by: nil, assignment_status: nil, creation: nil, closure: nil, terms: nil, request_options: nil)
        wrap_paginated(service: "cards", operation: "ListCards", is_mutation: false, resource_id: account_id) do |operation|
          params = compact_params(board_ids: board_ids, tag_ids: tag_ids, assignee_ids: assignee_ids, creator_ids: creator_ids, closer_ids: closer_ids, card_ids: card_ids, column_ids: column_ids, indexed_by: indexed_by, sorted_by: sorted_by, assignment_status: assignment_status, creation: creation, closure: closure, terms: terms)
          paginate("/#{path_param(account_id)}/cards.json", params: params, operation: operation, request_options: request_options)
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
      # @param board_ids [Array, nil] board ids
      # @param tag_ids [Array, nil] tag ids
      # @param assignee_ids [Array, nil] assignee ids
      # @param creator_ids [Array, nil] creator ids
      # @param closer_ids [Array, nil] closer ids
      # @param card_ids [Array, nil] card ids
      # @param column_ids [Array, nil] column ids
      # @param indexed_by [String, nil] Which cards to list. Only published cards are ever listed. By default closed cards and cards postponed to Not Now are left out: "closed", closure or closer_ids brings closed cards in, "not_now" lists postponed ones, and naming cards in card_ids lifts both exclusions for those cards. Each index then selects among what remains. "all" (default): no further selection. "maybe": open, not-postponed cards awaiting triage (in no column). "stalled" and "postponing_soon": open, not-postponed cards of that kind, even where closure, closer_ids or card_ids would bring others in. "golden": golden cards. "closed": closed cards. "not_now": open cards postponed to Not Now, always most recently active first (sorted_by has no effect). "draft" lists nothing, since drafts are never listed. Any other value lists the same cards as "all".
      # @param sorted_by [String, nil] "latest" (default, most recently active first), "newest" or "oldest" (by creation). Any other value sorts as "latest".
      # @param assignment_status [String, nil] "unassigned" lists only cards with no assignee; any other value is ignored.
      # @param creation [String, nil] Created within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored.
      # @param closure [String, nil] Closed within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored.
      # @param terms [Array, nil] terms
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, board_ids: nil, tag_ids: nil, assignee_ids: nil, creator_ids: nil, closer_ids: nil, card_ids: nil, column_ids: nil, indexed_by: nil, sorted_by: nil, assignment_status: nil, creation: nil, closure: nil, terms: nil, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "ListCards", is_mutation: false, resource_id: account_id) do |operation|
          params = compact_params(board_ids: board_ids, tag_ids: tag_ids, assignee_ids: assignee_ids, creator_ids: creator_ids, closer_ids: closer_ids, card_ids: card_ids, column_ids: column_ids, indexed_by: indexed_by, sorted_by: sorted_by, assignment_status: assignment_status, creation: creation, closure: closure, terms: terms)
          read_page("/#{path_param(account_id)}/cards.json", params: params, continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # create operation
      # @param account_id [String] account id ID
      # @param title [String] title
      # @param board_id [String] The board to create the card on. Required: without it the request is a 404.
      # @param description [String, nil] description
      # @param image [String, nil] The signed blob id of an image uploaded with CreateDirectUpload. A caller that can't make the upload has no value to send here.
      # @param created_at [String, nil] created at (RFC3339 (e.g., 2024-12-15T09:00:00Z))
      # @param last_active_at [String, nil] last active at (RFC3339 (e.g., 2024-12-15T09:00:00Z))
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(account_id:, title:, board_id:, description: nil, image: nil, created_at: nil, last_active_at: nil, request_options: nil)
        with_operation(service: "cards", operation: "CreateCard", is_mutation: true, resource_id: account_id) do |operation|
          http_post("/#{path_param(account_id)}/cards.json", body: compact_params(title: title, board_id: board_id, description: description, image: image, created_at: created_at, last_active_at: last_active_at), operation: operation, request_options: request_options).json
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "GetCard", is_mutation: false, resource_id: card_number) do |operation|
          http_get("/#{path_param(account_id)}/cards/#{path_param(card_number)}", operation: operation, request_options: request_options).json
        end
      end

      # Updates a card. Send at least one of title, description, image or created_at: an empty body is a 400. Moving a card between columns is TriageCard, and between boards MoveCard.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param title [String, nil] title
      # @param description [String, nil] Rich text (HTML). Omit it to leave the description as it is; "" clears it.
      # @param image [String, nil] The signed blob id of an image uploaded with CreateDirectUpload. A caller that can't make the upload has no value to send here.
      # @param created_at [String, nil] created at (RFC3339 (e.g., 2024-12-15T09:00:00Z))
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, card_number:, title: nil, description: nil, image: nil, created_at: nil, request_options: nil)
        with_operation(service: "cards", operation: "UpdateCard", is_mutation: true, resource_id: card_number) do |operation|
          http_patch("/#{path_param(account_id)}/cards/#{path_param(card_number)}", body: compact_params(title: title, description: description, image: image, created_at: created_at), operation: operation, request_options: request_options).json
        end
      end

      # delete operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "DeleteCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # Assigns the user to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param assignee_id [String] assignee id
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def assign(account_id:, card_number:, assignee_id:, request_options: nil)
        with_operation(service: "cards", operation: "AssignCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/assignments.json", body: compact_params(assignee_id: assignee_id), operation: operation, request_options: request_options)
          nil
        end
      end

      # move operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param board_id [String] The destination board. No column can be named: a card moved to another board arrives there in no column. A published, open card that isn't postponed then awaits triage; a draft, closed or postponed card keeps its state. Naming the board the card is already on changes nothing.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def move(account_id:, card_number:, board_id:, request_options: nil)
        with_operation(service: "cards", operation: "MoveCard", is_mutation: true, resource_id: card_number) do |operation|
          http_patch("/#{path_param(account_id)}/cards/#{path_param(card_number)}/board.json", body: compact_params(board_id: board_id), operation: operation, request_options: request_options).json
        end
      end

      # close operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def close(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "CloseCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/closure.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # reopen operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def reopen(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "ReopenCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/closure.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # gold operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def gold(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "GoldCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/goldness.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # ungold operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def ungold(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "UngoldCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/goldness.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # delete_image operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def delete_image(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "DeleteCardImage", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/image.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # Moves the card to Not Now. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def postpone(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "PostponeCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/not_now.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # pin operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def pin(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "PinCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/pin.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # Unpins the card for the caller. Unpinning a card the caller hasn't pinned currently fails with a 500, so a retry after a success fails: not idempotent.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def unpin(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "UnpinCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/pin.json", retryable: false, operation: operation, request_options: request_options)
          nil
        end
      end

      # publish_card operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def publish_card(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "PublishCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/publish.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # Assigns the caller to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def self_assign(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "SelfAssignCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/self_assignment.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # Tags the card, or untags it if it already has the tag. The tag is created when the account has none with that title. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param tag_title [String] The tag's title; surrounding whitespace and a leading "#" are stripped.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def tag(account_id:, card_number:, tag_title:, request_options: nil)
        with_operation(service: "cards", operation: "TagCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/taggings.json", body: compact_params(tag_title: tag_title), operation: operation, request_options: request_options)
          nil
        end
      end

      # Triages the card into a column of its board. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param column_id [String] A column on the card's board. Required: the controller finds it unconditionally.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def triage(account_id:, card_number:, column_id:, request_options: nil)
        with_operation(service: "cards", operation: "TriageCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/triage.json", body: compact_params(column_id: column_id), operation: operation, request_options: request_options)
          nil
        end
      end

      # Sends the card back to triage (Maybe?). Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def untriage(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "UnTriageCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/triage.json", retryable: false, operation: operation, request_options: request_options)
          nil
        end
      end

      # watch operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def watch(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "WatchCard", is_mutation: true, resource_id: card_number) do |operation|
          http_post("/#{path_param(account_id)}/cards/#{path_param(card_number)}/watch.json", retryable: true, operation: operation, request_options: request_options)
          nil
        end
      end

      # unwatch operation
      # @param account_id [String] account id ID
      # @param card_number [Integer] A card's number: the one shown on it, sequential within the account. Fizzy stores it as a 64-bit integer.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def unwatch(account_id:, card_number:, request_options: nil)
        with_operation(service: "cards", operation: "UnwatchCard", is_mutation: true, resource_id: card_number) do |operation|
          http_delete("/#{path_param(account_id)}/cards/#{path_param(card_number)}/watch.json", operation: operation, request_options: request_options)
          nil
        end
      end

      # search_cards operation
      # @param account_id [String] account id ID
      # @param q [String] q
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def search_cards(account_id:, q:, request_options: nil)
        wrap_paginated(service: "cards", operation: "SearchCards", is_mutation: false, resource_id: account_id) do |operation|
          params = compact_params(q: q)
          paginate("/#{path_param(account_id)}/search.json", params: params, operation: operation, request_options: request_options)
        end
      end

      # search_cards operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim and the query
      # parameters are ignored, since the continuation carries the query of the read
      # it continues; a continuation whose path is not the one these path parameters
      # build is refused with Fizzy::UsageError before any request.
      # @param account_id [String] account id ID
      # @param q [String, nil] q (required without a continuation; ignored with one)
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def search_cards_page(account_id:, q: nil, continuation: nil, request_options: nil)
        with_operation(service: "cards", operation: "SearchCards", is_mutation: false, resource_id: account_id) do |operation|
          require_first_page_params!(continuation, q: q)
          params = compact_params(q: q)
          read_page("/#{path_param(account_id)}/search.json", params: params, continuation: continuation, operation: operation, request_options: request_options)
        end
      end
    end
  end
end
