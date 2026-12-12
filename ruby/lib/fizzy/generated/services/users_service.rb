# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Users operations
    #
    # @generated from OpenAPI spec
    class UsersService < BaseService

      # list operation
      # @param account_id [String] account id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Enumerator<Hash>] paginated results
      def list(account_id:, request_options: nil)
        wrap_paginated(service: "users", operation: "ListUsers", is_mutation: false, resource_id: account_id) do |operation|
          paginate("/#{path_param(account_id)}/users.json", operation: operation, request_options: request_options)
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
        with_operation(service: "users", operation: "ListUsers", is_mutation: false, resource_id: account_id) do |operation|
          read_page("/#{path_param(account_id)}/users.json", continuation: continuation, operation: operation, request_options: request_options)
        end
      end

      # get operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get(account_id:, user_id:, request_options: nil)
        with_operation(service: "users", operation: "GetUser", is_mutation: false, resource_id: user_id) do |operation|
          http_get("/#{path_param(account_id)}/users/#{path_param(user_id)}", operation: operation, request_options: request_options).json
        end
      end

      # update operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param name [String, nil] The user's display name. Send it, `avatar`, or both: Fizzy answers 400 to a body with neither, and 422 to a blank name.
      # @param avatar [String, nil] The signed blob id of an image uploaded with CreateDirectUpload (`uploads.upload`'s `signedId`), to set as the user's avatar. A JPEG, PNG, GIF or WebP no larger than 4096 by 4096 pixels; anything else is a 422. To remove the avatar, use DeleteUserAvatar. (The endpoint also takes the file itself as a multipart upload, which this operation doesn't model: an upload sends it as JSON.)
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def update(account_id:, user_id:, name: nil, avatar: nil, request_options: nil)
        with_operation(service: "users", operation: "UpdateUser", is_mutation: true, resource_id: user_id) do |operation|
          http_patch("/#{path_param(account_id)}/users/#{path_param(user_id)}", body: compact_params(name: name, avatar: avatar), operation: operation, request_options: request_options).json
        end
      end

      # deactivate operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def deactivate(account_id:, user_id:, request_options: nil)
        with_operation(service: "users", operation: "DeactivateUser", is_mutation: true, resource_id: user_id) do |operation|
          http_delete("/#{path_param(account_id)}/users/#{path_param(user_id)}", operation: operation, request_options: request_options)
          nil
        end
      end

      # create_user_data_export operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create_user_data_export(account_id:, user_id:, request_options: nil)
        with_operation(service: "users", operation: "CreateUserDataExport", is_mutation: true, resource_id: user_id) do |operation|
          http_post("/#{path_param(account_id)}/users/#{path_param(user_id)}/data_exports.json", operation: operation, request_options: request_options).json
        end
      end

      # get_user_data_export operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param export_id [String] export id ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def get_user_data_export(account_id:, user_id:, export_id:, request_options: nil)
        with_operation(service: "users", operation: "GetUserDataExport", is_mutation: false, resource_id: export_id) do |operation|
          http_get("/#{path_param(account_id)}/users/#{path_param(user_id)}/data_exports/#{path_param(export_id)}", operation: operation, request_options: request_options).json
        end
      end

      # request_email_address_change operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param email_address [String] email address
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def request_email_address_change(account_id:, user_id:, email_address:, request_options: nil)
        with_operation(service: "users", operation: "RequestEmailAddressChange", is_mutation: true, resource_id: user_id) do |operation|
          http_post("/#{path_param(account_id)}/users/#{path_param(user_id)}/email_addresses.json", body: compact_params(email_address: email_address), operation: operation, request_options: request_options)
          nil
        end
      end

      # confirm_email_address_change operation
      # @param account_id [String] account id ID
      # @param user_id [String] user id ID
      # @param email_address_token [String] email address token ID
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def confirm_email_address_change(account_id:, user_id:, email_address_token:, request_options: nil)
        with_operation(service: "users", operation: "ConfirmEmailAddressChange", is_mutation: true, resource_id: email_address_token) do |operation|
          http_post("/#{path_param(account_id)}/users/#{path_param(user_id)}/email_addresses/#{path_param(email_address_token)}/confirmation.json", operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
