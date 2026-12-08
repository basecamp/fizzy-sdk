# frozen_string_literal: true

require "cgi/escape"
require_relative "../errors"

module Fizzy
  module Services
    # Base service class for Fizzy API services.
    #
    # Provides shared functionality for all service classes including:
    # - HTTP method delegation (http_get, http_post, etc.)
    # - Pagination support
    # - Operation hooks (with_operation, wrap_paginated)
    #
    # @example
    #   class CardsService < BaseService
    #     def list(board_id:)
    #       paginate("/boards/#{board_id}/cards")
    #     end
    #   end
    class BaseService
      # @param client [Object] the parent client (Client)
      def initialize(client)
        @client = client
        @hooks = client.hooks
      end

      protected

      # Wraps a service operation with hooks for observability.
      # @param service [String] service name (e.g., "boards")
      # @param operation [String] operation name (e.g., "list")
      # @param resource_type [String, nil] resource type (e.g., "Board")
      # @param is_mutation [Boolean] whether this is a write operation
      # @param resource_id [Integer, String, nil] resource ID
      # @yield the operation to execute
      # @return the result of the block
      def with_operation(service:, operation:, resource_type: nil, is_mutation: false, resource_id: nil)
        info = OperationInfo.new(
          service: service, operation: operation, resource_type: resource_type,
          is_mutation: is_mutation, resource_id: resource_id
        )
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        safe_hook { @hooks.on_operation_start(info) }
        # The block gets the info, which it passes to each request it makes, so
        # an app executor's request names the operation it belongs to.
        result = yield info
        duration = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round
        safe_hook { @hooks.on_operation_end(info, OperationResult.new(duration_ms: duration, error: nil)) }
        result
      rescue => e
        duration = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round
        safe_hook { @hooks.on_operation_end(info, OperationResult.new(duration_ms: duration, error: e)) }
        raise
      end

      # Wraps a lazy Enumerator so operation hooks fire around actual iteration,
      # not at enumerator creation time. Hooks fire when the consumer begins
      # iterating (.each, .to_a, .first, etc.) and end fires via ensure when
      # iteration completes, errors, or is cut short by break/take.
      def wrap_paginated(service:, operation:, is_mutation: false, resource_id: nil)
        info = OperationInfo.new(
          service: service, operation: operation,
          is_mutation: is_mutation, resource_id: resource_id
        )
        enum = yield info

        hooks = @hooks
        Enumerator.new do |yielder|
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          error = nil
          begin
            safe_hook { hooks.on_operation_start(info) }
            enum.each { |item| yielder.yield(item) }
          rescue => e
            error = e
            raise
          ensure
            duration = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round
            safe_hook { hooks.on_operation_end(info, OperationResult.new(duration_ms: duration, error: error)) }
          end
        end
      end

      # Invoke a hook callback, swallowing exceptions so hooks never break SDK behavior.
      def safe_hook
        yield
      rescue => e
        warn "Fizzy hook error: #{e.class}: #{e.message}"
      end

      # @return [Http] the HTTP client for direct access
      def http
        @client.http
      end

      # Helper to remove nil values from a hash.
      # @param hash [Hash] the input hash
      # @return [Hash] hash with nil values removed
      def compact_params(**kwargs)
        kwargs.compact
      end

      # Delegate HTTP methods to the client with http_ prefix to avoid conflicts
      # with service method names (e.g., service.get vs http_get)
      %i[get post put patch delete post_raw].each do |method|
        define_method(:"http_#{method}") do |*args, **kwargs, &block|
          @client.public_send(method, *args, **kwargs, &block)
        end
      end

      # Paginate doesn't conflict with service methods, keep as-is
      def paginate(...)
        @client.paginate(...)
      end

      # Reads one page of a link-paginated list (a page sibling's request)
      def read_page(...)
        @client.read_page(...)
      end

      # Escapes one path parameter as exactly one path segment, so a value
      # carrying "/", "?", "#", "%" or a space stays inside its own segment
      # instead of changing the request target: everything but RFC 3986's
      # unreserved characters is percent-encoded, as UTF-8. A value that cannot
      # be one segment at all is refused before anything is sent: an empty one
      # (nil included) collapses its segment, and "." and ".." are dot segments
      # a server or proxy resolves against the rest of the path. Every Fizzy SDK
      # refuses the same three.
      # @param value [Object] the argument, as its to_s
      # @return [String] the escaped segment
      # @raise [UsageError] for an empty, "." or ".." value
      def path_param(value)
        text = path_param_text(value)
        if text.empty? || text == "." || text == ".."
          raise Fizzy::UsageError.new("#{text.inspect} is not a path parameter value",
                                      hint: 'A path parameter must be one non-empty path segment other than "." or "..".')
        end
        text.b.gsub(/[^A-Za-z0-9\-._~]/n) { |byte| format("%%%02X", byte.ord) }.force_encoding(Encoding::UTF_8)
      end

      # A path argument as UTF-8 text, whatever encoding it came in, so every
      # SDK escapes the same character to the same bytes and a UTF-16 "." is
      # still a dot segment.
      # @raise [UsageError] for a value with no UTF-8 spelling, or not valid in its own encoding
      def path_param_text(value)
        text = value.to_s.encode(Encoding::UTF_8)
        text.valid_encoding? ? text : raise(EncodingError)
      rescue EncodingError
        raise Fizzy::UsageError.new("A path parameter is not valid text in its encoding",
                                    hint: "Pass the ID as the API returned it.")
      end

      # A page sibling's check of the query parameters its walk requires
      # (README, "Single-page reads", step 1): without a continuation (nil or
      # empty, as read_page reads it) the first request needs each of them, so
      # a missing one is a usage error before any request. With a continuation
      # they are ignored, so none is needed.
      # @param continuation [String, nil] the sibling's continuation argument
      # @param required [Hash] each walk-required query parameter by name
      # @raise [UsageError] when there is no continuation and one is nil
      def require_first_page_params!(continuation, **required)
        missing = required.select { |_, value| value.nil? }.keys
        if (continuation.nil? || continuation == "") && missing.any?
          raise Fizzy::UsageError.new(
            "#{missing.join(", ")} required to read the first page (no continuation given)"
          )
        end
      end
    end
  end
end
