# frozen_string_literal: true

require "set"
require "uri"

module Fizzy
  # URL resolution (spec/url-resolution.md): which modeled read does a Fizzy
  # URL from outside the program (a pasted card link, a notification's target,
  # a +url+ in a response) address? Offline and never guessing: the paths it
  # knows are the generated {ResourceRoutes} table, and this module is only the
  # matching algorithm, a port of go/pkg/fizzy/resolve.go. It sends nothing,
  # reads nothing and calls no hook.
  #
  # The URL is read as written: no URI parser repairs or decodes it, and every
  # check runs on its bytes, so a non-ASCII or invalid UTF-8 string is
  # +:invalid+ rather than an exception.
  #
  # @api private — {AccountClient#resolve_url} is the public surface.
  module UrlResolver
    # The length of every id Fizzy writes: a UUID in base 36, padded to 25
    # (lib/rails_ext/active_record_uuid_type.rb BASE36_LENGTH).
    FIZZY_ID_LENGTH = 25
    FIZZY_ID = /\A[0-9a-z]{#{FIZZY_ID_LENGTH}}\z/

    DEFAULT_PORTS = { "https" => 443, "http" => 80 }.freeze

    # A byte step 1a refuses: at or below U+0020, U+007F, non-ASCII, or "\".
    FORBIDDEN_BYTE = /[\x00-\x20\x7F-\xFF\\]/n

    HOST_LABEL = /\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/

    # Each route's paths, split into segment matchers once: a literal String,
    # or the label row a {label} segment binds.
    COMPILED = ResourceRoutes::ROUTES.map do |route|
      labels = route[:labels].to_h { |label| [ "{#{label[:name]}}", label ] }
      paths = route[:paths].map { |path| path.split("/").map { |part| labels.fetch(part, part) }.freeze }
      { route: route, paths: paths.freeze }.freeze
    end.freeze

    module_function

    # @param url [String] the URL to resolve
    # @param base_url [String] the client's configured base URL
    # @param account_id [String] the account client's id
    # @param origins [Enumerable<String>, String, nil] further origins to accept
    # @return [ResolvedUrl]
    # @raise [UsageError] for a malformed origin, before +url+ is read
    def resolve(url, base_url:, account_id:, origins: nil)
      accepted = accepted_origins(base_url, origins)
      resolve_raw(url, accepted, account_id.to_s)
    end

    # The contract's acceptedOrigins: the base URL's origin, its origin
    # family, and the caller's origins, each validated.
    def accepted_origins(base_url, origins)
      accepted = Set.new
      base = base_origin(base_url)
      if base
        accepted << base
        ResourceRoutes::ORIGIN_FAMILIES.each do |family|
          members = family.map { |member| origin_of(member) }
          accepted.merge(members) if members.include?(base)
        end
      end
      each_origin(origins) { |origin| accepted << caller_origin!(origin) }
      accepted
    end

    # +origins+ one entry at a time, so the first bad one is refused before a
    # later one is even produced.
    def each_origin(origins, &)
      case origins
      when nil then nil
      when String then yield origins
      when Enumerable then origins.each(&)
      else raise UsageError.new("resolver origins must be a String or an Enumerable of Strings")
      end
    end

    # The configured base URL's origin key, read as the client reads it
    # (URI.parse; Config has already validated it), or nil.
    def base_origin(base_url)
      uri = URI.parse(base_url.to_s)
      scheme = uri.scheme&.downcase
      host = uri.host&.downcase
      [ scheme, host, uri.port ].join(":") if DEFAULT_PORTS.key?(scheme) && host && !host.empty? && uri.port
    rescue URI::Error
      nil
    end

    # Step 3 of acceptedOrigins: exactly a scheme and an authority (a lone
    # trailing "/" allowed), https unless the host is localhost by the rule
    # the client applies to its base URL ({Security.localhost?}).
    def caller_origin!(origin)
      ascii = origin.is_a?(String) && !origin.b.match?(FORBIDDEN_BYTE) ? origin.b.force_encoding(Encoding::UTF_8) : nil
      parts = ascii && split_authority(ascii)
      if parts.nil? || ![ "", "/" ].include?(parts[3])
        raise UsageError.new("resolver origin refused: it is not a scheme and authority with no path")
      elsif parts[0] != "https" && !Security.localhost?(ascii)
        raise UsageError.new("resolver origin refused: plain http is allowed only for localhost")
      else
        parts.take(3).join(":")
      end
    end

    # The origin key ("scheme:host:port", lowercased, port always written) of
    # a URL as written, or nil when step 1b would refuse it.
    def origin_of(url)
      parts = url.b.match?(FORBIDDEN_BYTE) ? nil : split_authority(url)
      parts&.take(3)&.join(":")
    end

    # Step 1b: the lowercased scheme and host, the port (the scheme's default
    # when none is written), and what follows the authority; nil when the
    # string does not begin with a scheme and a valid authority.
    def split_authority(raw)
      match = raw.match(%r{\A(https?)://([^/?#]*)(.*)\z}mi)
      host, colon, port = match ? match[2].partition(":") : []
      scheme = match && match[1].downcase

      if match.nil? || !valid_host?(host) || (!colon.empty? && !valid_port?(port))
        nil
      else
        [ scheme, host.downcase, colon.empty? ? DEFAULT_PORTS.fetch(scheme) : port.to_i, match[3] ]
      end
    end

    def valid_host?(host)
      !host.empty? && host.split(".", -1).all? { |label| label.match?(HOST_LABEL) }
    end

    def valid_port?(port)
      port.match?(/\A[0-9]{1,5}\z/) && port.to_i.between?(1, 65_535)
    end

    # Steps 1 to 8.
    def resolve_raw(url, accepted, account_id)
      raw = url.is_a?(URI::Generic) ? url.to_s : url
      bytes = raw.is_a?(String) ? raw.b : nil

      if bytes.nil? || bytes.match?(FORBIDDEN_BYTE)
        ResolvedUrl.new(outcome: :invalid)
      else
        # Only ASCII is left, so the bytes read the same in any encoding.
        resolve_ascii(bytes.force_encoding(Encoding::UTF_8), accepted, account_id)
      end
    end

    def resolve_ascii(raw, accepted, account_id)
      scheme, host, port, rest = split_authority(raw)
      path, _, fragment = rest.to_s.partition("#")
      path = path.partition("?").first

      if scheme.nil? || path.match?(/%(?![0-9A-Fa-f]{2})/)
        ResolvedUrl.new(outcome: :invalid)
      elsif !accepted.include?([ scheme, host, port ].join(":"))
        ResolvedUrl.new(outcome: :foreign)
      elsif path.empty? || path == "/"
        ResolvedUrl.new(outcome: :unrecognized)
      else
        resolve_path(path.delete_suffix("/").split("/", -1).drop(1), fragment, account_id)
      end
    end

    # Steps 3 (segments) and 4: Fizzy's AccountSlug reads any digit run and
    # writes it with to_s, so ids compare as digit strings with leading zeros
    # stripped, never as parsed integers.
    def resolve_path(segments, fragment, account_id)
      slug = segments.first.to_s
      account = slug.match?(/\A[0-9]+\z/) ? slug.sub(/\A0+/, "") : ""

      if segments.any? { |segment| unsafe_segment?(segment) }
        ResolvedUrl.new(outcome: :invalid)
      elsif account.empty?
        ResolvedUrl.new(outcome: :unrecognized)
      elsif !account_id.match?(/\A[0-9]+\z/) || account != account_id.sub(/\A0+/, "")
        ResolvedUrl.new(outcome: :other_account, account_id: account)
      else
        match(segments.drop(1), fragment, account)
      end
    end

    # Step 3: a segment that is empty, a dot segment in any case or
    # percent-encoding, or that holds an encoded slash or backslash.
    def unsafe_segment?(segment)
      segment.empty? || %w[. ..].include?(segment.gsub(/%2e/i, ".")) || segment.match?(/%2f|%5c/i)
    end

    # Steps 5 to 8. The table is unambiguous, so the first match is the match.
    def match(segments, fragment, account)
      segments = segments[0...-1] + [ segments.last.delete_suffix(".json") ] if segments.last&.end_with?(".json")
      found = COMPILED.lazy.flat_map { |compiled| compiled[:paths].map { |path| [ compiled[:route], path ] } } \
        .filter_map { |route, path| (values = match_path(path, segments)) && [ route, values ] }.first

      if found
        resource(*found, fragment, account)
      else
        ResolvedUrl.new(outcome: :unrecognized, account_id: account)
      end
    end

    # Step 6 for one path: each label's value by keyword, or nil.
    def match_path(path, segments)
      values = {}
      matched = path.length == segments.length && path.zip(segments).all? do |part, segment|
        if part.is_a?(String)
          part == segment
        else
          value = parse_label(part, segment)
          values[part[:key]] = value unless value.nil?
          !value.nil?
        end
      end
      values if matched
    end

    # A label's value, typed as the generated read method takes it, or nil.
    def parse_label(label, segment)
      if label[:type] == :id
        segment.dup.freeze if fizzy_id?(segment)
      else
        parse_int(segment, label[:max])
      end
    end

    # Steps 7 and 8.
    def resource(route, values, fragment, account)
      id = fragment.delete_prefix("comment_")
      ref = ResourceRef.new(
        kind: route[:kind],
        operation: route[:operation],
        params: route[:labels].to_h { |label| [ label[:key], values.fetch(label[:key]) ] },
        anchor: fragment.start_with?("comment_") && fizzy_id?(id) ? id : nil
      )
      ResolvedUrl.new(outcome: :resource, account_id: account, resource: ref)
    end

    # An integer label: ASCII digits, no leading zero, 1 to max.
    def parse_int(segment, max)
      value = segment.match?(/\A[1-9][0-9]{0,18}\z/) ? segment.to_i : nil
      value if value && value <= max
    end

    # An id label: exactly 25 characters of [0-9a-z].
    def fizzy_id?(segment)
      segment.match?(FIZZY_ID)
    end
  end
end
