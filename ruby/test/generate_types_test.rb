# frozen_string_literal: true

# The types generator: open enums as constant modules, instants by format,
# and refusal (before anything is written) of what it cannot map.

require_relative "test_helper"
require "json"
require "tmpdir"

load File.expand_path("../scripts/generate-types.rb", __dir__)

class GenerateTypesTest < Minitest::Test
  def doc(schemas)
    { "components" => { "schemas" => schemas } }
  end

  def render(schemas)
    TypeGenerator.new(doc(schemas)).render
  end

  def open_enum(values)
    { "anyOf" => [ { "type" => "string", "enum" => values }, { "type" => "string" } ], "x-fizzy-open-enum" => true }
  end

  def model(properties)
    { "type" => "object", "properties" => properties }
  end

  def refusal(schemas)
    assert_raises(ArgumentError) { render(schemas) }.message
  end

  def test_an_open_enum_becomes_a_constants_module_and_its_members_stay_raw
    code = render(
      "Status" => open_enum(%w[active in_progress]),
      "Thing" => model(
        "status" => { "$ref" => "#/components/schemas/Status" },
        "statuses" => { "type" => "array", "items" => { "$ref" => "#/components/schemas/Status" } }
      )
    )

    assert_includes code, "module Status\n"
    assert_includes code, 'ACTIVE = "active"'
    assert_includes code, 'IN_PROGRESS = "in_progress"'
    assert_includes code, "ALL = [\n        ACTIVE,\n        IN_PROGRESS,\n      ].freeze"
    assert_includes code, 'status: data["status"],'
    assert_includes code, 'statuses: data["statuses"]'
    refute_includes code, "Status.from_json"
    refute_includes code, "Status = Data.define"
    RubyVM::InstructionSequence.compile(code)
  end

  def test_the_collapsed_form_generates_the_same_types_as_the_wrapped_form
    collapsed = { "type" => "string", "enum" => %w[a b], "x-fizzy-open-enum" => true }
    thing = model("s" => { "$ref" => "#/components/schemas/S" })

    assert_equal render("S" => open_enum(%w[a b]), "Thing" => thing), render("S" => collapsed, "Thing" => thing)
  end

  def test_instants_are_typed_by_format_not_by_name
    code = render(
      "Thing" => model(
        "created_at" => { "type" => "string", "format" => "date-time" },
        "expires_at" => { "type" => "string" },
        "seen" => { "type" => "string", "format" => "date-time" },
        "pings" => { "type" => "array", "items" => { "type" => "string", "format" => "date-time" } }
      )
    )

    assert_includes code, 'created_at: TypeHelpers.parse_instant(data["created_at"], "Thing.created_at"),'
    assert_includes code, 'seen: TypeHelpers.parse_instant(data["seen"], "Thing.seen"),'
    assert_includes code, 'expires_at: data["expires_at"],'
    assert_includes code, 'pings: data["pings"]&.map { |item| TypeHelpers.parse_instant(item, "Thing.pings[]") }'
  end

  def test_refuses_a_calendar_date
    message = refusal("Thing" => model("due_on" => { "type" => "string", "format" => "date" }))

    assert_equal "Thing.due_on: format: date has no Ruby mapping yet; port basecamp-sdk's CalendarDate when " \
                 "Fizzy renders one", message
  end

  def test_refuses_a_calendar_date_inside_array_items
    message = refusal("Thing" => model("days" => { "type" => "array", "items" => { "type" => "string", "format" => "date" } }))

    assert_match(/\AThing\.days\[\]: format: date has no Ruby mapping yet/, message)
  end

  def test_refuses_a_date_or_date_time_member
    message = refusal("Thing" => model("starts_at" => { "type" => "string", "x-fizzy-date-or-date-time" => true }))

    assert_match(/\AThing\.starts_at: x-fizzy-date-or-date-time has no Ruby mapping yet/, message)
  end

  def test_a_refusal_writes_nothing
    Dir.mktmpdir do |dir|
      out = File.join(dir, "types.rb")
      generator = TypeGenerator.new(doc("Thing" => model("due_on" => { "type" => "string", "format" => "date" })))

      assert_raises(ArgumentError) { capture_io { generator.generate(out) } }
      refute_path_exists out
    end
  end

  def test_refuses_a_malformed_open_enum_wrapper
    bad = { "anyOf" => [ { "type" => "string", "enum" => %w[a] }, { "type" => "integer" } ], "x-fizzy-open-enum" => true }

    assert_match(/E: x-fizzy-open-enum wrapper must be exactly/, assert_raises(ArgumentError) { TypeGenerator.new(doc("E" => bad)) }.message)
  end

  def test_refuses_an_enum_not_marked_open
    assert_match(/not marked x-fizzy-open-enum/, refusal("E" => { "type" => "string", "enum" => %w[a] }))
  end

  def test_refuses_two_values_spelling_one_constant
    assert_match(/same constant: IN_PROGRESS/, refusal("E" => open_enum(%w[in_progress InProgress])))
  end

  def test_refuses_a_non_string_enum
    assert_match(/only string enums/, refusal("E" => { "type" => "integer", "enum" => [ 1, 2 ], "x-fizzy-open-enum" => true }))
  end

  def test_refuses_a_value_spelling_the_all_constant
    assert_match(/reserved constant ALL/, refusal("E" => open_enum(%w[all])))
  end

  def test_refuses_an_enum_named_like_an_existing_types_constant
    assert_match(/TypeHelpers collides/, refusal("TypeHelpers" => open_enum(%w[a])))
  end

  def test_a_multi_line_description_stays_inside_comments
    code = render("Thing" => model("a" => { "type" => "string" }).merge("description" => "One.\nTwo (`x`).\n\nThree."))

    assert_includes code, "    # One.\n    # Two (`x`).\n    #\n    # Three.\n"
    RubyVM::InstructionSequence.compile(code)
  end

  # The checked-in spec renders to the checked-in types.rb: the generator is
  # what produced it, and nobody edited it by hand.
  def test_the_spec_renders_the_committed_types
    root = File.expand_path("..", __dir__)
    rendered = TypeGenerator.new(File.join(root, "../openapi.json")).render

    assert_equal File.read(File.join(root, "lib/fizzy/generated/types.rb"), encoding: "UTF-8"), rendered
  end
end
