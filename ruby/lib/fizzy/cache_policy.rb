# frozen_string_literal: true

module Fizzy
  # The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and
  # Reactive Reads"; README, "Cache policy"): how one read uses what is
  # stored. It is a request-options value under {KEY}, the one key in
  # {RequestOptions#values} the SDK reads.
  #
  # Each value means what the matching RFC 9111 §5.2.1 request directive
  # means, one request wide:
  # - {DEFAULT}: no directive. With the ETag store ({Cache}), revalidate: send
  #   the stored validator; a 304 is answered from the store.
  # - {CACHE_ONLY}: +only-if-cached+. With the store, answered from it
  #   without sending anything; nothing stored is {CacheMissError}, never
  #   retried.
  # - {NETWORK_ONLY}: +no-cache+. Go to the origin first; a 304 confirms what
  #   is stored, and what comes back is stored.
  #
  # Without the store, a GET under {CACHE_ONLY} or {NETWORK_ONLY} carries
  # +Cache-Control: only-if-cached+ or +no-cache+, set before the caller's
  # headers so a caller +Cache-Control+ replaces it, and the transport (a
  # Faraday middleware or adapter) still finds the key in the options. Under
  # an app executor the policy reaches +call+ in the request options and the
  # header is set too. The policy applies to GETs only: on any other request
  # it has no effect, and an app executor is handed {DEFAULT} in its place.
  # Any other value under the key is {DEFAULT}.
  #
  # @example A cache-only read
  #   opts = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => Fizzy::CachePolicy::CACHE_ONLY })
  #   client.boards.list(account_id: "1", request_options: opts).to_a
  module CachePolicy
    # The request-options key the SDK reads.
    KEY = Object.new.tap { |key| key.define_singleton_method(:inspect) { "Fizzy::CachePolicy::KEY" } }.freeze

    # Revalidate (no directive).
    DEFAULT = :default
    # only-if-cached: answered from what is stored, or cache_miss.
    CACHE_ONLY = :cache_only
    # no-cache: go to the origin before using anything stored.
    NETWORK_ONLY = :network_only

    # The RFC 9111 request directive each policy stands for.
    DIRECTIVES = { CACHE_ONLY => "only-if-cached", NETWORK_ONLY => "no-cache" }.freeze
    private_constant :DIRECTIVES

    # The policy a call's options carry; anything unrecognised is {DEFAULT}.
    # @param options [RequestOptions, nil]
    # @return [Symbol]
    def self.of(options)
      value = options&.values&.[](KEY)
      DIRECTIVES.key?(value) ? value : DEFAULT
    end

    # The Cache-Control directive a GET carries under the call's policy, or nil.
    # @api private
    # @param method [Symbol, String] the request method
    # @param options [RequestOptions, nil]
    # @return [String, nil]
    def self.directive(method, options)
      method.to_s.casecmp?("get") ? DIRECTIVES[of(options)] : nil
    end

    # The options an app executor is handed for a request: on anything but a
    # GET, a policy other than {DEFAULT} under the key is replaced with
    # {DEFAULT}, so a write called with {CACHE_ONLY} is sent rather than
    # refused as a miss. Anything else is handed over as given.
    # @api private
    # @param method [Symbol, String]
    # @param options [RequestOptions]
    # @return [RequestOptions]
    def self.for_executor(method, options)
      if method.to_s.casecmp?("get") || !options.values.key?(KEY) || options.values[KEY] == DEFAULT
        options
      else
        RequestOptions.new(values: options.values.merge(KEY => DEFAULT), headers: options.headers,
          configure: options.configure, freshness: options.freshness)
      end
    end
  end
end
