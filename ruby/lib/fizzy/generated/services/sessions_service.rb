# frozen_string_literal: true

module Fizzy
  module Services
    # Service for Sessions operations
    #
    # @generated from OpenAPI spec
    class SessionsService < BaseService

      # Starts a magic-link sign-in and answers the pending authentication token.
      # @param email_address [String] email address
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def create(email_address:, request_options: nil)
        with_operation(service: "sessions", operation: "CreateSession", is_mutation: true) do |operation|
          http_post("/session.json", body: compact_params(email_address: email_address), operation: operation, request_options: request_options).json
        end
      end

      # destroy operation
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def destroy(request_options: nil)
        with_operation(service: "sessions", operation: "DestroySession", is_mutation: true) do |operation|
          http_delete("/session.json", retryable: false, operation: operation, request_options: request_options)
          nil
        end
      end

      # Redeems the code from a magic-link email for a session token.
      # @param code [String] The code from the magic-link email.
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [Hash] response data
      def redeem_magic_link(code:, request_options: nil)
        with_operation(service: "sessions", operation: "RedeemMagicLink", is_mutation: true) do |operation|
          http_post("/session/magic_link.json", body: compact_params(code: code), operation: operation, request_options: request_options).json
        end
      end

      # complete_signup operation
      # @param full_name [String] full name
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def complete_signup(full_name:, request_options: nil)
        with_operation(service: "sessions", operation: "CompleteSignup", is_mutation: true) do |operation|
          http_post("/signup/completion.json", body: compact_params(full_name: full_name), operation: operation, request_options: request_options)
          nil
        end
      end

      # complete_join operation
      # @param name [String] name
      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport
      # @return [void]
      def complete_join(name:, request_options: nil)
        with_operation(service: "sessions", operation: "CompleteJoin", is_mutation: true) do |operation|
          http_post("/users/joins.json", body: compact_params(name: name), operation: operation, request_options: request_options)
          nil
        end
      end
    end
  end
end
