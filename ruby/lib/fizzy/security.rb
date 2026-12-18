# frozen_string_literal: true

require "uri"

module Fizzy
  # Security helpers for URL validation, message truncation, and header redaction.
  # Used across the SDK to enforce HTTPS, prevent SSRF, and protect sensitive data.
  module Security
    MAX_ERROR_MESSAGE_BYTES = 500
    MAX_RESPONSE_BODY_BYTES = 50 * 1024 * 1024 # 50 MB
    MAX_ERROR_BODY_BYTES = 1 * 1024 * 1024      # 1 MB

    def self.truncate(str, max = MAX_ERROR_MESSAGE_BYTES)
      return str if str.nil? || str.bytesize <= max

      max <= 3 ? str.byteslice(0, max) : str.byteslice(0, max - 3) + "..."
    end

    def self.require_https!(url, label = "URL")
      uri = URI.parse(url.to_s)
      raise UsageError.new("#{label} must use HTTPS: #{url}") unless uri.scheme&.downcase == "https"
    rescue URI::InvalidURIError
      raise UsageError.new("Invalid #{label}: #{url}")
    end

    def self.same_origin?(a, b)
      ua = URI.parse(a)
      ub = URI.parse(b)
      return false if ua.scheme.nil? || ub.scheme.nil?

      ua.scheme.downcase == ub.scheme.downcase &&
        normalize_host(ua) == normalize_host(ub)
    rescue URI::InvalidURIError
      false
    end

    # Whether url names a user or password, which a redirect must never carry.
    def self.userinfo?(url)
      !URI.parse(url).userinfo.nil?
    rescue URI::InvalidURIError
      false
    end

    # The origin of url, for an error message: a URL's path and query can be signed.
    def self.origin(url)
      uri = URI.parse(url)
      if uri.scheme && uri.host
        default_port = uri.port.nil? || (uri.scheme.downcase == "https" && uri.port == 443) || (uri.scheme.downcase == "http" && uri.port == 80)
        default_port ? "#{uri.scheme.downcase}://#{uri.host.downcase}" : "#{uri.scheme.downcase}://#{uri.host.downcase}:#{uri.port}"
      else
        "an unparsable URL"
      end
    rescue URI::InvalidURIError
      "an unparsable URL"
    end

    def self.resolve_url(base, target)
      URI.join(base, target).to_s
    rescue URI::InvalidURIError
      target
    end

    def self.normalize_host(uri)
      host = uri.host&.downcase
      port = uri.port
      return host if port.nil?
      return host if uri.scheme&.downcase == "https" && port == 443
      return host if uri.scheme&.downcase == "http" && port == 80

      "#{host}:#{port}"
    end

    def self.check_body_size!(body, max, label = "Response")
      return if body.nil?

      if body.bytesize > max
        raise Fizzy::APIError.new(
          "#{label} body too large (#{body.bytesize} bytes, max #{max})"
        )
      end
    end

    def self.localhost?(url)
      uri = URI.parse(url.to_s)
      host = uri.host&.downcase
      return false if host.nil?

      host == "localhost" ||
        host == "127.0.0.1" ||
        host == "::1" ||
        host == "[::1]" ||
        host.end_with?(".localhost")
    rescue URI::InvalidURIError
      false
    end

    # Whether +url+ may use plain HTTP: an http(s) URL on a localhost-class
    # host, or on one of +development_hosts+ (a config's
    # +development_http_hosts+, already validated and lowercased).
    #
    # This is the HTTPS exemption ONLY. A development host gets no
    # same-origin waiver: every caller that admits a URL by this predicate
    # also holds it to the base URL's origin.
    #
    # @param url [String]
    # @param development_hosts [Array<String>, nil]
    # @return [Boolean]
    def self.permits_cleartext?(url, development_hosts = nil)
      localhost?(url) || development_host?(url, development_hosts)
    end

    # Whether +url+ is an http(s) URL whose host is exactly one of
    # +development_hosts+, case-insensitively, on any port. The host is the
    # one URI.parse reads, the parser Faraday dials with, so
    # "http://listed.test@evil.test/" is evil.test, not listed.test. Exact
    # match only: listing "a.test" admits neither "x.a.test" nor "test".
    # @param url [String]
    # @param development_hosts [Array<String>, nil]
    # @return [Boolean]
    def self.development_host?(url, development_hosts)
      uri = URI.parse(url.to_s)
      host = uri.host&.downcase
      !development_hosts.nil? && !host.nil? && \
        %w[http https].include?(uri.scheme&.downcase) && \
        development_hosts.include?(host)
    rescue URI::Error
      false
    end

    # Takes no client configuration, so it keeps the plain localhost rule:
    # a config's development_http_hosts are honored where the config is.
    def self.require_https_unless_localhost!(url, label = "URL")
      return if localhost?(url)

      require_https!(url, label)
    end

    # A credential as inspect and pretty_print render it: [REDACTED], or the
    # value's own inspect when it is nil or empty, which hides nothing (as the
    # generated types render a bearer member).
    # @api private
    def self.redacted_inspect(value)
      value.nil? || value.to_s.empty? ? value.inspect : "[REDACTED]"
    end

    # Headers that contain sensitive values and should be redacted.
    SENSITIVE_HEADERS = %w[
      authorization
      cookie
      set-cookie
      x-csrf-token
    ].freeze

    # Returns a copy of the headers with sensitive values replaced by "[REDACTED]".
    #
    # @param headers [Hash] the headers hash (case-insensitive keys)
    # @return [Hash] a new hash with sensitive values redacted
    def self.redact_headers(headers)
      result = {}
      headers.each do |key, value|
        result[key] = SENSITIVE_HEADERS.include?(key.to_s.downcase) ? "[REDACTED]" : value
      end
      result
    end
  end
end
