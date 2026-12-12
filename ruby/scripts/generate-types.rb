#!/usr/bin/env ruby
# frozen_string_literal: true

# Generates Ruby type stubs from OpenAPI schema definitions.
#
# Usage: ruby scripts/generate-types.rb [--openapi ../openapi.json] [--output lib/fizzy/generated/types.rb]
#
# Produces a types.rb file with:
# - Struct-based domain types for each schema
# - Nested type support for composed schemas
# - A constants module for each open enum (x-fizzy-open-enum)
# - Time for every format: date-time member, and to_wire/to_json to encode back
# - Documentation from OpenAPI descriptions
#
# Refuses (raises ArgumentError before writing anything) what it cannot map:
# a malformed open-enum wrapper, an enum it cannot spell as constants, and a
# format: date or x-fizzy-date-or-date-time member.

require "json"
require "fileutils"
require_relative "wire_formats"

# Generates Ruby type stubs from OpenAPI schema definitions.
class TypeGenerator
  # Constants Fizzy::Types holds besides the generated ones.
  RESERVED_TYPE_CONSTANTS = %w[TypeHelpers].freeze

  # +openapi+ is the path to openapi.json or its parsed document. Open enums
  # are read through WireFormats.collapse_open_enums, whichever form the
  # document writes them in.
  def initialize(openapi)
    doc = openapi.is_a?(Hash) ? openapi : JSON.parse(File.read(openapi, encoding: "UTF-8"))
    @openapi = WireFormats.collapse_open_enums(doc)
    @schemas = @openapi.dig("components", "schemas") || {}
  end

  def generate(output_path)
    source = render
    FileUtils.mkdir_p(File.dirname(output_path))
    File.write(output_path, source)
    puts "Generated #{output_path} (#{sorted_schemas.count { |n, _| !internal_schema?(n) }} types)"
  end

  # The whole of types.rb. Raises ArgumentError on anything it cannot map, so a
  # refusal writes nothing.
  def render
    enums = open_enums

    lines = []
    lines << "# frozen_string_literal: true"
    lines << ""
    lines << "# @generated from OpenAPI spec — do not edit by hand"
    lines << "#"
    lines << "# These types provide structured access to API response data."
    lines << "# Each type is a Data.define (Ruby 3.2+) with keyword initialization."
    lines << ""
    lines << "require \"json\""
    lines << "require \"time\""
    lines << ""
    lines << "module Fizzy"
    lines << "  module Types"
    type_helpers_lines.each { |l| lines << (l.empty? ? "" : "    #{l}") }
    lines << ""

    sorted_schemas.each do |name, schema|
      next if internal_schema?(name)

      type_lines = enums.key?(name) ? generate_enum(name, schema) : generate_type(name, schema)
      type_lines.each { |l| lines << (l.empty? ? "" : "    #{l}") }
      lines << ""
    end

    lines << "  end"
    lines << "end"
    lines << ""

    lines.join("\n")
  end

  # Every open enum as name => schema, sorted by name. Each becomes a module of
  # String constants; the members holding one stay Strings, so a value Fizzy
  # adds later reads and re-encodes as sent. Raises on an enum this generator
  # cannot place: one not marked open, one whose values are not all Strings,
  # two values that spell the same constant, a value whose constant would
  # shadow ALL, or a name that collides with a constant Types already holds.
  def open_enums
    sorted_schemas.each_with_object({}) do |(name, schema), enums|
      next unless WireFormats.enum_schema?(schema)

      problem =
        if schema[WireFormats::OPEN_ENUM] != true
          "not marked #{WireFormats::OPEN_ENUM}; every enum in this SDK is open"
        elsif schema["type"] != "string" || !schema["enum"].all?(String)
          "only string enums are supported"
        elsif RESERVED_TYPE_CONSTANTS.include?(name)
          "#{name} collides with an existing constant in Fizzy::Types"
        else
          constants = schema["enum"].map { |v| WireFormats.enum_constant_name(v) }
          dupes = constants.tally.select { |_, n| n > 1 }.keys
          if dupes.any?
            "values spell the same constant: #{dupes.join(", ")}"
          elsif constants.include?(WireFormats::ENUM_ALL_CONSTANT)
            "a value spells the reserved constant #{WireFormats::ENUM_ALL_CONSTANT}"
          end
        end
      raise ArgumentError, "open enum #{name}: #{problem}" if problem

      enums[name] = schema
    end
  end

  private

  # Decoding and encoding helpers the generated types share.
  def type_helpers_lines
    <<~'RUBY'.lines.map(&:chomp)
      # Decoding and encoding helpers the generated types share.
      module TypeHelpers
        # RFC 3339: a full date, a time with an optional fraction, and an offset.
        # Every field is range-checked before parsing (the day against its
        # month below): Time.iso8601 rolls an out-of-range day, hour or offset
        # minute over into the next one.
        INSTANT = /\A(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|60)(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/i

        module_function

        # A format: date-time member as a Time, keeping its fraction and its
        # offset. nil stays nil and a Time passes through; anything that is not
        # an RFC 3339 instant raises ArgumentError naming the member.
        def parse_instant(value, member)
          return value if value.nil? || value.is_a?(Time)

          match = value.is_a?(String) && INSTANT.match(value)
          instant = match && Date.valid_date?(match[1].to_i, match[2].to_i, match[3].to_i, Date::GREGORIAN) && begin
            Time.iso8601(value)
          rescue ArgumentError
            nil # in shape but out of range, e.g. month 13
          end
          instant || raise(ArgumentError, "#{member}: not an RFC 3339 instant: #{value.inspect}")
        end

        # A Time as RFC 3339 in its own offset, with as many fraction digits
        # (none, 3, 6 or 9) as it needs.
        def format_instant(time)
          digits = [ 0, 3, 6 ].find { |d| (time.subsec * (10**d)).denominator == 1 } || 9
          time.iso8601(digits)
        end

        # A decoded value back in its JSON form.
        def wire(value)
          case value
          when Time then format_instant(value)
          when Array then value.map { |item| wire(item) }
          else value.respond_to?(:to_wire) ? value.to_wire : value
          end
        end
      end
    RUBY
  end

  # A description as comment lines, one per source line, so a multi-line
  # description cannot leave bare text in the generated source.
  def comment_lines(text)
    text.to_s.split(/\r?\n/).map { |line| line.strip.empty? ? "#" : "# #{line}" }
  end

  def generate_enum(name, schema)
    lines = []
    lines.concat(comment_lines(schema["description"]) << "#") if schema["description"]
    lines << "# Open enum (#{WireFormats::OPEN_ENUM}): the values this SDK knows. A member"
    lines << "# holding one stays a String, so a value Fizzy adds later is kept as sent."
    lines << "# @generated"
    lines << "module #{name}"
    schema["enum"].each do |value|
      lines << "  #{WireFormats.enum_constant_name(value)} = #{value.dump}"
    end
    lines << ""
    lines << "  # Every value this SDK knows, in spec order."
    lines << "  #{WireFormats::ENUM_ALL_CONSTANT} = ["
    schema["enum"].each { |value| lines << "    #{WireFormats.enum_constant_name(value)}," }
    lines << "  ].freeze"
    lines << "end"
    lines
  end

  def sorted_schemas
    @schemas.sort_by { |name, _| name }
  end

  def internal_schema?(name)
    name.end_with?("Input", "Request") || name.start_with?("__")
  end

  def generate_type(name, schema)
    lines = []
    properties = schema["properties"] || {}
    required_fields = schema["required"] || []
    description = schema["description"]

    lines.concat(comment_lines(description)) if description
    lines << "# @generated"

    fields = properties.map do |field_name, field_schema|
      ruby_name = to_snake_case(field_name)
      ruby_type = schema_to_ruby_type(field_schema)
      required = required_fields.include?(field_name)
      { name: ruby_name, json_name: field_name, type: ruby_type, required: required, \
        description: field_schema["description"], schema: field_schema }
    end

    if fields.empty?
      lines << "#{name} = Data.define"
      return lines
    end

    field_names = fields.map { |f| ":#{f[:name]}" }.join(", ")
    lines << "#{name} = Data.define(#{field_names}) do"

    fields.each do |f|
      doc = typed_member_doc(f[:schema])
      lines << "  # @!attribute [r] #{f[:name]}" << "  #   #{doc}" if doc
    end

    lines << "  # @param data [Hash] raw JSON response"
    lines << "  def self.from_json(data)"
    lines << "    new("

    fields.each_with_index do |f, i|
      comma = i < fields.length - 1 ? "," : ""
      accessor = "data[\"#{f[:json_name]}\"]"
      value = json_value_expression(f[:schema], accessor, "#{name}.#{f[:json_name]}")
      lines << "      #{f[:name]}: #{value}#{comma}"
    end

    lines << "    )"
    lines << "  end"
    lines << ""
    lines << "  # The JSON object this decodes from: instants as RFC 3339, nested types"
    lines << "  # as objects, absent (nil) members left out."
    lines << "  # @return [Hash]"
    lines << "  def to_wire"
    lines << "    {"
    fields.each_with_index do |f, i|
      comma = i < fields.length - 1 ? "," : ""
      lines << "      #{f[:json_name].dump} => TypeHelpers.wire(#{f[:name]})#{comma}"
    end
    lines << "    }.compact"
    lines << "  end"
    lines << ""
    lines << "  def to_json(*args)"
    lines << "    to_wire.to_json(*args)"
    lines << "  end"
    lines.concat(redacted_rendering(fields)) if fields.any? { |f| bearer_member?(f[:schema]) }
    lines << "end"

    lines
  end

  # Whether a member is a bearer member: its x-fizzy-sensitive carries
  # bearer: true. Every SDK renders exactly that set as [REDACTED]
  # (basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted"), keyed on the
  # spec, never on a hand list.
  def bearer_member?(schema)
    sensitive = schema && schema["x-fizzy-sensitive"]
    sensitive.is_a?(Hash) && sensitive["bearer"] == true
  end

  # inspect (and so p, irb and string interpolation of the value, through
  # to_s) and pretty_print (pp) for a type with a bearer member: each bearer
  # member as [REDACTED], a nil or empty one as itself, every other member as
  # Data shows it. Data defines its own to_s and pretty_print, so both are
  # replaced too. The value, to_h, to_wire, to_json and equality are
  # unchanged.
  def redacted_rendering(fields)
    parts = fields.map do |f|
      n = f[:name]
      if bearer_member?(f[:schema])
        "#{n}=" + '#{' + n + ".nil? || " + n + '.to_s.empty? ? ' + n + '.inspect : "[REDACTED]"}'
      else
        "#{n}=" + '#{' + n + ".inspect}"
      end
    end
    [
      "",
      "  # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];",
      "  # a nil or empty one as itself. The value and the wire are unchanged.",
      "  def inspect",
      '    "#<data #{self.class.name} ' + parts.join(", ") + '>"',
      "  end",
      "  alias_method :to_s, :inspect",
      "",
      "  def pretty_print(pp)",
      "    pp.text(inspect)",
      "  end"
    ]
  end

  # How from_json reads one member. An open-enum member, and an array of them,
  # keeps the raw String; an object ref becomes its type; an instant (format:
  # date-time, never a name suffix) becomes a Time.
  def json_value_expression(schema, accessor, member)
    refuse_unmapped_format(schema, member)
    refuse_unmapped_format(schema["items"], "#{member}[]") if schema["type"] == "array"

    if WireFormats.enum_ref_name(schema, @schemas)
      accessor
    elsif map_ref?(schema)
      accessor
    elsif (ref_name = schema_ref_name(schema))
      "#{accessor} && #{ref_name}.from_json(#{accessor})"
    elsif schema["type"] == "array" && WireFormats.enum_ref_name(schema["items"], @schemas)
      accessor
    elsif schema["type"] == "array" && (item_ref_name = schema_ref_name(schema["items"]))
      "#{accessor}&.map { |item| #{item_ref_name}.from_json(item) }"
    elsif schema["type"] == "array" && WireFormats.wire_format(schema["items"]) == :date_time
      "#{accessor}&.map { |item| TypeHelpers.parse_instant(item, #{"#{member}[]".dump}) }"
    elsif WireFormats.wire_format(schema) == :date_time
      "TypeHelpers.parse_instant(#{accessor}, #{member.dump})"
    else
      accessor
    end
  end

  def refuse_unmapped_format(schema, member)
    problem = WireFormats.unmapped_wire_format(schema)
    raise ArgumentError, "#{member}: #{problem}" if problem
  end

  # The YARD line for a member whose Ruby value is not what its JSON type
  # alone says, or nil.
  def typed_member_doc(schema)
    if (enum_name = WireFormats.enum_ref_name(schema, @schemas))
      "@return [String, nil] one of #{enum_name}::ALL, or a value Fizzy added since (open enum: kept as sent)"
    elsif WireFormats.wire_format(schema) == :date_time
      "@return [Time, nil] instant (format: date-time, RFC 3339 on the wire)"
    end
  end

  # A ref to a string-keyed map (additionalProperties, no properties), such as
  # StringMap: its value is the Hash as sent, keys and all, with no type to
  # decode it into.
  def map_ref?(schema)
    ref_name = schema_ref_name(schema)
    target = ref_name && @schemas[ref_name]
    !!(target && target["additionalProperties"] && !target["properties"])
  end

  def schema_ref_name(schema)
    return nil unless schema && schema["$ref"]

    schema["$ref"].split("/").last
  end

  def schema_to_ruby_type(schema)
    return "Object" unless schema

    ref_name = schema_ref_name(schema)
    return "String" if ref_name && WireFormats.enum_ref_name(schema, @schemas)
    return ref_name if ref_name
    return "Time" if WireFormats.wire_format(schema) == :date_time

    case schema["type"]
    when "integer" then "Integer"
    when "number" then "Float"
    when "boolean" then "Boolean"
    when "array"
      item_type = schema_to_ruby_type(schema["items"])
      "Array<#{item_type}>"
    when "object" then "Hash"
    else "String"
    end
  end

  def to_snake_case(str)
    str.gsub(/([a-z\d])([A-Z])/, '\1_\2')
       .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
       .downcase
  end
end

if __FILE__ == $PROGRAM_NAME
  openapi_path = nil
  output_path = nil

  i = 0
  while i < ARGV.length
    case ARGV[i]
    when "--openapi"
      openapi_path = ARGV[i + 1]
      i += 2
    when "--output"
      output_path = ARGV[i + 1]
      i += 2
    else
      i += 1
    end
  end

  openapi_path ||= File.expand_path("../../openapi.json", __dir__)
  output_path ||= File.expand_path("../lib/fizzy/generated/types.rb", __dir__)

  unless File.exist?(openapi_path)
    warn "Error: OpenAPI file not found: #{openapi_path}"
    exit 1
  end

  begin
    TypeGenerator.new(openapi_path).generate(output_path)
  rescue ArgumentError => e
    abort "Error: #{e.message}"
  end
end
