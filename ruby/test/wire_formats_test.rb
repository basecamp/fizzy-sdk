# frozen_string_literal: true

# The Ruby generators read a member's wire form from its OpenAPI format, never
# from its name, and read every open enum through one collapse. These pin the
# predicates against inputs the checked-in spec does not happen to contain.

require_relative "test_helper"
require "json"
require_relative "../scripts/wire_formats"

class WireFormatsTest < Minitest::Test
  def test_format_decides_the_wire_form
    assert_equal :date_time, WireFormats.wire_format("type" => "string", "format" => "date-time")
    assert_equal :date, WireFormats.wire_format("type" => "string", "format" => "date")
    assert_equal :date_or_date_time, WireFormats.wire_format("type" => "string", "x-fizzy-date-or-date-time" => true)
  end

  # The suffix rule this replaced: a name never makes a member an instant.
  def test_names_do_not_make_an_instant
    assert_nil WireFormats.wire_format("type" => "string")
    assert_nil WireFormats.wire_format("type" => "string", "format" => "password")
    assert_nil WireFormats.wire_format("type" => "string", "x-fizzy-date-or-date-time" => "true")
    assert_nil WireFormats.wire_format(nil)
  end

  def test_only_date_and_date_or_date_time_are_unmapped
    assert_match(/format: date has no Ruby mapping yet; port basecamp-sdk's CalendarDate/,
                 WireFormats.unmapped_wire_format("type" => "string", "format" => "date"))
    assert_match(/x-fizzy-date-or-date-time has no Ruby mapping yet/,
                 WireFormats.unmapped_wire_format("type" => "string", "x-fizzy-date-or-date-time" => true))
    assert_nil WireFormats.unmapped_wire_format("type" => "string", "format" => "date-time")
    assert_nil WireFormats.unmapped_wire_format("type" => "string")
  end

  # A query parameter or a request member is refused as surely as a response
  # model's member: the walk covers the whole document.
  def test_unmapped_formats_are_found_anywhere_in_the_document
    doc = {
      "paths" => { "/cards.json" => { "get" => { "parameters" => [
        { "name" => "since", "in" => "query", "schema" => { "type" => "string", "format" => "date" } }
      ] } } },
      "components" => { "schemas" => {
        "CreateThingRequestContent" => { "properties" => {
          "due" => { "type" => "string", "x-fizzy-date-or-date-time" => true },
          "at" => { "type" => "string", "format" => "date-time" }
        } }
      } }
    }

    problems = WireFormats.unmapped_wire_formats(doc)

    assert_equal 2, problems.length, problems.inspect
    assert_match(/\Acomponents\.schemas\.CreateThingRequestContent\.properties\.due: x-fizzy-date-or-date-time/, problems[0])
    assert_match(%r{\Apaths\./cards\.json\.get\.parameters\[0\]\.schema: format: date has no Ruby mapping}, problems[1])
    assert_raises(ArgumentError) { WireFormats.refuse_unmapped_wire_formats(doc) }
    assert_empty WireFormats.unmapped_wire_formats(JSON.parse(File.read(File.expand_path("../../openapi.json", __dir__))))
  end

  def test_enum_ref_name_resolves_only_enum_components
    schemas = {
      "CardStatus" => { "type" => "string", "enum" => %w[drafted] },
      "User" => { "type" => "object", "properties" => { "id" => {} } }
    }

    assert_equal "CardStatus", WireFormats.enum_ref_name({ "$ref" => "#/components/schemas/CardStatus" }, schemas)
    assert_nil WireFormats.enum_ref_name({ "$ref" => "#/components/schemas/User" }, schemas)
    assert_nil WireFormats.enum_ref_name({ "type" => "string" }, schemas)
  end

  def test_enum_constant_names
    {
      "drafted" => "DRAFTED",
      "in_progress" => "IN_PROGRESS",
      "Kanban::Card" => "KANBAN_CARD",
      "AutolinkedImage" => "AUTOLINKED_IMAGE",
      "2fa" => "V_2FA"
    }.each do |value, constant|
      assert_equal constant, WireFormats.enum_constant_name(value), value
    end
  end

  # The shared contract every language's open-enum collapse meets.
  COLLAPSE_CONTRACT = JSON.parse(
    File.read(File.expand_path("../../conformance/open-enum-collapse.json", __dir__), encoding: "UTF-8")
  )

  def test_collapse_reads_the_anyof_wrapper_back_as_one_enum_key_order_included
    out = WireFormats.collapse_open_enums(COLLAPSE_CONTRACT["wrapped"])

    assert_equal JSON.generate(COLLAPSE_CONTRACT["collapsed"]), JSON.generate(out)
  end

  def test_collapse_leaves_the_collapsed_form_as_it_is
    out = WireFormats.collapse_open_enums(COLLAPSE_CONTRACT["collapsed"])

    assert_equal JSON.generate(COLLAPSE_CONTRACT["collapsed"]), JSON.generate(out)
  end

  def test_collapse_does_not_modify_its_input
    wrapped = JSON.parse(JSON.generate(COLLAPSE_CONTRACT["wrapped"]))
    WireFormats.collapse_open_enums(wrapped)

    assert_equal COLLAPSE_CONTRACT["wrapped"], wrapped
  end

  def test_collapse_refuses_every_malformed_wrapper
    refute_empty COLLAPSE_CONTRACT["refused"]
    COLLAPSE_CONTRACT["refused"].each do |entry|
      error = assert_raises(ArgumentError, entry["why"]) { WireFormats.collapse_open_enum("Bad", entry["schema"]) }
      assert_match(/Bad/, error.message)
      doc = { "components" => { "schemas" => { "Bad" => entry["schema"] } } }
      assert_raises(ArgumentError, entry["why"]) { WireFormats.collapse_open_enums(doc) }
    end
  end
end
