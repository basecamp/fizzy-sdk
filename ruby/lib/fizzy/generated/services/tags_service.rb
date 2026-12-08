# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Tags operations
    #
    # @generated from OpenAPI spec
    class TagsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, request_options: nil)
        wrap_paginated(service: "tags", operation: "ListTags", is_mutation: false, resource_id: account_id) do |operation|
          paginate("/#{path_param(account_id)}/tags.json", operation: operation, request_options: request_options)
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
        with_operation(service: "tags", operation: "ListTags", is_mutation: false, resource_id: account_id) do |operation|
          read_page("/#{path_param(account_id)}/tags.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end
    end
  end
end
