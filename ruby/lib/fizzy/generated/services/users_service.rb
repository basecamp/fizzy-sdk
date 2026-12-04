# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Users operations
    #
    # @generated from OpenAPI spec
    class UsersService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:)
        wrap_paginated(service: "users", operation: "ListUsers", is_mutation: false, resource_id: account_id) do
          paginate("/#{account_id}/users.json")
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
      # @return [Fizzy::Page] this page's items and the continuation for the next one
      def list_page(account_id:, continuation: nil)
        with_operation(service: "users", operation: "ListUsers", is_mutation: false, resource_id: account_id) do
          read_page("/#{account_id}/users.json", continuation: continuation)
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @return [Hash] response data
      def get(account_id:, user_id:)
        with_operation(service: "users", operation: "GetUser", is_mutation: false, resource_id: user_id) do
          http_get("/#{account_id}/users/#{user_id}").json
        end
      end

      # update operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param name [String] Required: the controller expects a `user` object, so an empty body is a 400.
      # @return [Hash] response data
      def update(account_id:, user_id:, name:)
        with_operation(service: "users", operation: "UpdateUser", is_mutation: true, resource_id: user_id) do
          http_patch("/#{account_id}/users/#{user_id}", body: compact_params(name: name)).json
        end
      end

      # deactivate operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @return [void]
      def deactivate(account_id:, user_id:)
        with_operation(service: "users", operation: "DeactivateUser", is_mutation: true, resource_id: user_id) do
          http_delete("/#{account_id}/users/#{user_id}")
          nil
        end
      end

      # create_user_data_export operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @return [Hash] response data
      def create_user_data_export(account_id:, user_id:)
        with_operation(service: "users", operation: "CreateUserDataExport", is_mutation: true, resource_id: user_id) do
          http_post("/#{account_id}/users/#{user_id}/data_exports.json").json
        end
      end

      # get_user_data_export operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param export_id [String] export id ID
      # @return [Hash] response data
      def get_user_data_export(account_id:, user_id:, export_id:)
        with_operation(service: "users", operation: "GetUserDataExport", is_mutation: false, resource_id: export_id) do
          http_get("/#{account_id}/users/#{user_id}/data_exports/#{export_id}").json
        end
      end

      # request_email_address_change operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param email_address [String] email address
      # @return [void]
      def request_email_address_change(account_id:, user_id:, email_address:)
        with_operation(service: "users", operation: "RequestEmailAddressChange", is_mutation: true, resource_id: user_id) do
          http_post("/#{account_id}/users/#{user_id}/email_addresses.json", body: compact_params(email_address: email_address))
          nil
        end
      end

      # confirm_email_address_change operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param email_address_token [String] email address token ID
      # @return [void]
      def confirm_email_address_change(account_id:, user_id:, email_address_token:)
        with_operation(service: "users", operation: "ConfirmEmailAddressChange", is_mutation: true, resource_id: email_address_token) do
          http_post("/#{account_id}/users/#{user_id}/email_addresses/#{email_address_token}/confirmation.json")
          nil
        end
      end
    end
  end
end
