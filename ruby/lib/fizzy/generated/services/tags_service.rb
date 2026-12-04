# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Tags operations
    #
    # @generated from OpenAPI spec
    class TagsService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:)
        wrap_paginated(service: "tags", operation: "ListTags", is_mutation: false, resource_id: account_id) do
          paginate("/#{account_id}/tags.json")
        end
      end

      # list operation
      #
      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass
      # the returned page's #next back as continuation: to read the page after it.
      # With a continuation the request is a GET to it verbatim: the other arguments
      # (path parameters and filters) are ignored, since the continuation carries the
      # query of the read it continues.
      # @param account_id [String] account id ID
      # @param continuation [String, nil] a previous page's #next from this method; nil or empty
      #   reads the first page. It must be an absolute URL on the configured base URL's origin,
      #   or Fizzy::UsageError is raised before any request.
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, continuation: nil)
        with_operation(service: "tags", operation: "ListTags", is_mutation: false, resource_id: account_id) do
          read_page("/#{account_id}/tags.json", continuation: continuation)
        end
      end
    end
  end
end
