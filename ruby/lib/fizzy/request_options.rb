# frozen_string_literal: true

module Fizzy
  # Per-call request options (README, "Request options"; basecamp-sdk SPEC §13
  # "Per-Call Request Options"): what a caller attaches to one call for the
  # transport it brought, carried unread to that transport on every request the
  # call makes -- each retry attempt, the replay after a 401 token refresh,
  # every page a walk fetches.
  #
  # - +values+ is opaque, but for the one key the SDK owns,
  #   {CachePolicy::KEY}. The SDK never reads any other, nor copies into the
  #   request, logs or serializes it; key it by something the caller owns (a Symbol or an object
  #   it exported). The transport (Faraday middleware or an adapter the app
  #   installs through {Client#initialize}'s +faraday:+ seam) reads it from the
  #   Faraday request context:
  #   +env.request.context[Fizzy::RequestOptions::CONTEXT_KEY]+ is this
  #   object, so +.values+ is right there.
  # - +headers+ are extra request headers, sent on every request the call
  #   makes. A caller header replaces a same-named header the SDK does not own.
  #   The SDK's own headers (+Authorization+, +Cookie+, +User-Agent+, +Accept+,
  #   +Content-Type+, compared case-insensitively) are refused, as are the
  #   transport's framing and routing headers, a name that is not an RFC 9110
  #   token, two names that differ only by ASCII case (which one would win is
  #   the stack's choice, not the caller's), and a value carrying CR, LF or
  #   NUL: each is a {UsageError} raised here, at construction, so no request
  #   is ever sent. +Cookie+ is owned because {CookieAuth} sends the session
  #   as one; it is refused whichever auth strategy the client uses.
  # - +configure+ is an optional callable receiving the +Faraday::Request+ on
  #   every attempt and page, after the SDK's own headers and the caller's, just
  #   before the request enters the middleware stack. It can change anything,
  #   owned headers included; that is the escape hatch the refusal is not. It
  #   cannot change the request's origin (scheme, host, port) or its method:
  #   either is a {UsageError} and the request is not sent.
  #
  # Caller headers and +configure+ apply to API-origin requests only: a raw
  # call to an absolute URL on another origin is refused before anything is
  # sent, with options or without, since it would carry the credential too.
  #
  # One key in +values+ is the SDK's own: {CachePolicy::KEY}, the call's
  # cache policy, which the SDK reads (basecamp-sdk SPEC §13 "Cache Policy and
  # Reactive Reads"). Every other key is the caller's.
  #
  # @example A tracing tag chosen per call, read by the app's middleware
  #   TRACE_TAG = Object.new.freeze  # a key the app owns
  #   opts = Fizzy::RequestOptions.new(values: { TRACE_TAG => "sync-job-42" })
  #   client.boards.list(account_id: "1", request_options: opts)
  #   # ...and in a Faraday middleware installed with Client.new(faraday: ->(c) { c.use ... }):
  #   #   tag = env.request.context&.dig(Fizzy::RequestOptions::CONTEXT_KEY)&.values&.[](TRACE_TAG)
  #
  # @example The SDK's cache policy
  #   opts = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => Fizzy::CachePolicy::CACHE_ONLY })
  class RequestOptions
    # The Faraday request-context key the options ride under.
    CONTEXT_KEY = :fizzy_request_options

    # The SDK's own headers, lower-cased. A caller header naming one is refused.
    # Cookie joins basecamp-sdk's four: CookieAuth carries the session in it.
    OWNED_HEADERS = %w[authorization cookie user-agent accept content-type].freeze

    # Framing and routing are the transport's. One list in every SDK, whatever
    # Faraday's adapter would let through: one that sends it lets a caller
    # reframe or reroute the request.
    TRANSPORT_HEADERS = %w[host content-length transfer-encoding connection keep-alive upgrade expect te trailer].freeze

    # RFC 9110 §5.6.2 token.
    TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

    # Characters a header value must not carry. Both patterns are matched
    # against a binary view, so a value or name in a broken encoding is judged
    # by its bytes rather than raising ArgumentError.
    UNSAFE_VALUE = /[\r\n\0]/

    # @return [Hash] the caller's opaque values (a frozen copy), never read by the SDK but for {CachePolicy::KEY}
    attr_reader :values

    # @return [Hash{String => String}] extra request headers (frozen)
    attr_reader :headers

    # @return [#call, nil] hook receiving the Faraday::Request before each send
    attr_reader :configure

    # @param values [Hash] opaque caller-keyed values for the transport
    # @param headers [Hash{String, Symbol => String}] extra request headers
    # @param configure [#call, nil] called with the Faraday::Request before each send
    # @raise [UsageError] on an owned or transport header, a non-token name,
    #   two names differing only by case, a non-String value or one carrying
    #   CR, LF or NUL, a non-Hash +values+, or a +configure+ that is not callable
    def initialize(values: {}, headers: {}, configure: nil)
      raise UsageError.new("request_options values must be a Hash") unless values.is_a?(Hash)
      raise UsageError.new("request_options configure must respond to #call") \
        unless configure.nil? || configure.respond_to?(:call)

      # A frozen shallow copy: the caller's Hash changing later, or one call's
      # transport writing into EMPTY's, cannot reach another call. One already
      # frozen is kept as is, so options derived from others share it.
      @values = values.frozen? ? values : values.dup.freeze
      @headers = RequestOptions.validate_headers(headers)
      @configure = configure
    end

    # With each credential header ({Security.redact_headers}: a caller's
    # X-Csrf-Token, say) as [REDACTED]: an ExecutorRequest renders the options
    # it carries beside the headers they were merged into.
    def inspect
      "#<#{self.class.name} values=#{values.inspect} headers=#{Security.redact_headers(headers).inspect} " \
        "configure=#{configure.inspect}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(pp)
      pp.text(inspect)
    end

    # Whether these options change nothing about a request.
    # @return [Boolean]
    def empty?
      values.empty? && headers.empty? && configure.nil?
    end

    # Refuses anything but a RequestOptions or nil, so a stray Hash is a usage
    # error at the call rather than a NoMethodError mid-request.
    # @api private
    # @param options [RequestOptions, nil]
    # @return [RequestOptions, nil]
    def self.check!(options)
      unless options.nil? || options.is_a?(RequestOptions)
        raise UsageError.new("request_options must be a Fizzy::RequestOptions, got #{options.class}")
      end

      options
    end

    # @api private
    def self.validate_headers(headers)
      raise UsageError.new("request_options headers must be a Hash") unless headers.is_a?(Hash)

      headers.each_with_object({}) do |(name, value), out|
        name = name.to_s
        # The token check comes first: it is ASCII-only, so the downcase below
        # never sees a string in a broken encoding.
        raise UsageError.new("request_options header name #{name.inspect} is not an HTTP token") \
          unless name.b.match?(TOKEN)
        if OWNED_HEADERS.include?(name.downcase)
          raise UsageError.new("request_options header #{name.inspect} is owned by the SDK", \
            hint: "Authorization, Cookie, User-Agent, Accept and Content-Type are set by the SDK; " \
                  "use configure to change them deliberately.")
        end
        raise UsageError.new("request_options header #{name.inspect} is managed by the HTTP transport " \
          "(framing or routing) and cannot be set per call") if TRANSPORT_HEADERS.include?(name.downcase)
        # Faraday's header map folds case, so of two names differing only by
        # case one would silently replace the other.
        duplicate = out.each_key.find { |seen| seen.casecmp?(name) }
        raise UsageError.new("request_options headers #{duplicate.inspect} and #{name.inspect} " \
          "differ only by case") if duplicate
        raise UsageError.new("request_options header #{name} must have a String value") \
          unless value.is_a?(String)
        raise UsageError.new("request_options header #{name} value contains CR, LF or NUL") \
          if value.b.match?(UNSAFE_VALUE)

        out[name] = value.dup.freeze
      end.freeze
    end

    # The options a call carries when it gave none.
    EMPTY = new.freeze
  end
end
