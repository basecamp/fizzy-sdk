# frozen_string_literal: true

# Typed values in the generated Fizzy::Types. Every expectation is derived from
# openapi.json, never from the generated constants, so a generator that dropped
# a value, spelled two values as one constant, or typed an instant by its
# member name fails here.

require_relative "test_helper"
require "json"
require "time"
require_relative "../scripts/wire_formats"

class GeneratedTypedValuesTest < Minitest::Test
  # Through the generators' collapse: openapi.json writes each open enum as
  # anyOf [known values, string].
  OPENAPI = WireFormats.collapse_open_enums(
    JSON.parse(File.read(File.expand_path("../../openapi.json", __dir__), encoding: "UTF-8"))
  )
  SCHEMAS = OPENAPI.dig("components", "schemas")
  ENUMS = SCHEMAS.select { |_, s| s["enum"].is_a?(Array) }

  # The Data types the generator emits with members.
  MODELS = SCHEMAS.select do |name, s|
    s["properties"].is_a?(Hash) && !s["properties"].empty? && !name.end_with?("Input", "Request")
  end

  # Every [model, json member, enum] where a member refs an open enum.
  ENUM_MEMBERS = MODELS.flat_map do |name, s|
    s["properties"].filter_map do |prop, ps|
      enum = WireFormats.enum_ref_name(ps, SCHEMAS)
      [ name, prop, enum ] if enum
    end
  end

  def types
    Fizzy::Types
  end

  def attr(prop)
    prop.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
  end

  def test_the_spec_declares_the_seven_open_enums
    assert_equal %w[AccessTokenPermission BoardInvolvement BundleEmailFrequency CardStatus ExportStatus
                    UserRole WebhookDeliveryState], ENUMS.keys.sort
    ENUMS.each_value { |schema| assert_equal true, schema["x-fizzy-open-enum"] }
  end

  def test_eleven_response_members_hold_an_open_enum
    assert_equal [
      %w[AccessToken permission AccessTokenPermission], %w[AccountExport status ExportStatus],
      %w[ActivityEventable status CardStatus], %w[BoardAccessUser involvement BoardInvolvement],
      %w[BoardAccessUser role UserRole], %w[Card status CardStatus], %w[DataExport status ExportStatus],
      %w[NotificationCard status CardStatus], %w[NotificationSettings bundle_email_frequency BundleEmailFrequency],
      %w[User role UserRole], %w[WebhookDelivery state WebhookDeliveryState]
    ], ENUM_MEMBERS.sort
  end

  # One distinct String constant per spec value, and ALL lists exactly the
  # spec's values in the spec's order.
  def test_every_enum_value_has_one_distinct_constant
    ENUMS.each do |name, schema|
      mod = types.const_get(name)
      values = schema["enum"]
      named = (mod.constants - [ :ALL ]).to_h { |c| [ c, mod.const_get(c) ] }

      assert_equal values.length, named.length, "#{name}: one constant per value"
      assert_equal values.sort, named.values.sort, "#{name}: constants spell exactly the spec values"
      assert_equal values, mod::ALL, "#{name}::ALL"
      assert_predicate mod::ALL, :frozen?
      named.each_value { |value| assert_instance_of String, value }
    end
  end

  # Every value of every enum, through every member that holds it: decodes as
  # the known constant and re-encodes as sent.
  def test_every_known_value_decodes_as_its_constant_and_round_trips
    ENUM_MEMBERS.each do |model, prop, enum|
      klass = types.const_get(model)
      mod = types.const_get(enum)
      ENUMS[enum]["enum"].each do |value|
        decoded = klass.from_json(prop => value)
        constant = mod.const_get(WireFormats.enum_constant_name(value))

        assert_equal constant, decoded.public_send(attr(prop)), "#{model}.#{prop} = #{value}"
        assert_includes mod::ALL, decoded.public_send(attr(prop))
        assert_equal({ prop => value }, decoded.to_wire, "#{model}.#{prop} = #{value} re-encodes")
        assert_equal({ prop => value }, JSON.parse(decoded.to_json))
      end
    end
  end

  def test_unknown_values_decode_and_reencode_unchanged
    ENUM_MEMBERS.each do |model, prop, enum|
      decoded = types.const_get(model).from_json(prop => "added_later")

      assert_equal "added_later", decoded.public_send(attr(prop)), "#{model}.#{prop}"
      refute_includes types.const_get(enum)::ALL, "added_later"
      assert_equal({ prop => "added_later" }, JSON.parse(decoded.to_json), "#{model}.#{prop} re-encodes")
    end
  end

  def test_an_unknown_status_inside_a_nested_card_survives_the_round_trip
    wire = {
      "id" => "c1", "status" => "archived", "created_at" => "2026-03-25T09:00:00.123+05:30",
      "last_active_at" => "2026-03-25T15:11:04Z",
      "creator" => { "id" => "u1", "role" => "guest", "created_at" => "2026-01-01T00:00:00.500Z" },
      "assignees" => [ { "id" => "u2", "role" => "admin", "created_at" => "2026-01-02T03:04:05-08:00" } ]
    }
    card = types::Card.from_json(wire)

    assert_equal "archived", card.status
    assert_equal "guest", card.creator.role
    assert_equal types::UserRole::ADMIN, card.assignees.first.role
    assert_equal wire, JSON.parse(card.to_json)
  end

  # Every member the spec marks format: date-time, in every generated type,
  # decodes to Time, and no other member does. Driven by the spec, so a member
  # typed by its name instead of its format fails.
  def test_exactly_the_format_date_time_members_are_instants
    instants = []
    MODELS.each do |name, schema|
      klass = types.const_get(name)
      schema["properties"].each do |prop, ps|
        next unless ps["type"] == "string" && !ps.key?("$ref")

        decoded = klass.from_json(prop => "2022-11-22T17:56:27Z").public_send(attr(prop))
        if ps["format"] == "date-time"
          assert_equal Time.utc(2022, 11, 22, 17, 56, 27), decoded, "#{name}.#{prop}"
          instants << "#{name}.#{prop}"
        else
          assert_equal "2022-11-22T17:56:27Z", decoded, "#{name}.#{prop} is not an instant"
        end
      end
    end

    assert_equal 29, instants.length, instants.inspect
    assert_includes instants, "Notification.read_at"
    assert_includes instants, "CreateCardRequestContent.created_at"
  end

  def test_request_side_created_at_is_an_instant_too
    assert_equal Time.utc(2026, 1, 1),
                 types::CreateCardRequestContent.from_json("created_at" => "2026-01-01T00:00:00Z").created_at
  end

  def test_instants_decode_with_and_without_fraction_and_with_any_offset
    {
      "2022-10-28T08:23:58.169Z" => [ Time.utc(2022, 10, 28, 8, 23, 58.169r), 0 ],
      "2022-10-28T08:23:58.169+05:30" => [ Time.utc(2022, 10, 28, 2, 53, 58.169r), 19_800 ],
      "2022-11-22T17:56:27Z" => [ Time.utc(2022, 11, 22, 17, 56, 27), 0 ],
      "2022-11-22T17:56:27-08:00" => [ Time.utc(2022, 11, 23, 1, 56, 27), -28_800 ],
      "2022-11-22T17:56:27.123456z" => [ Time.utc(2022, 11, 22, 17, 56, 27.123456r), 0 ]
    }.each do |wire, (instant, offset)|
      decoded = types::Card.from_json("created_at" => wire).created_at

      assert_instance_of Time, decoded
      assert_equal instant, decoded, wire
      assert_equal instant.subsec, decoded.subsec, "#{wire}: fraction kept"
      assert_equal offset, decoded.utc_offset, "#{wire}: offset kept"
    end
  end

  # RFC 3339 in the instant's own offset, as many fraction digits as it needs.
  def test_instants_reencode_as_rfc3339
    {
      "2022-10-28T08:23:58.169Z" => "2022-10-28T08:23:58.169Z",
      "2022-10-28T08:23:58.169+05:30" => "2022-10-28T08:23:58.169+05:30",
      "2022-11-22T17:56:27Z" => "2022-11-22T17:56:27Z",
      "2022-11-22T17:56:27.000Z" => "2022-11-22T17:56:27Z",
      "2022-11-22T17:56:27.5-08:00" => "2022-11-22T17:56:27.500-08:00",
      "2022-11-22T17:56:27.123456Z" => "2022-11-22T17:56:27.123456Z"
    }.each do |wire, encoded|
      card = types::Card.from_json("created_at" => wire)

      assert_equal encoded, card.to_wire["created_at"], wire
      assert_equal Time.iso8601(wire), Time.iso8601(JSON.parse(card.to_json)["created_at"]), "#{wire}: same instant"
    end
  end

  def test_an_absent_or_null_instant_is_nil
    assert_nil types::Notification.from_json({}).read_at
    assert_nil types::Notification.from_json("read_at" => nil).read_at
    refute types::Notification.from_json("read_at" => nil).to_wire.key?("read_at")
  end

  def test_a_decoded_type_decodes_again_from_its_own_values
    card = types::Card.from_json("created_at" => "2022-11-22T17:56:27Z")

    assert_equal card, types::Card.from_json("created_at" => card.created_at)
  end

  def test_a_malformed_instant_fails_the_decode
    [ "2022-11-22", "2022-11-22T17:56:27", "2022-11-22 17:56:27Z", "2022-13-01T00:00:00Z", "2026-02-30T12:00:00Z",
      "2022-11-22T24:00:00Z", "2022-11-22T17:56:27+05:60", "yesterday", "", 1_669_139_787 ]
      .each do |wire|
        error = assert_raises(ArgumentError, wire.inspect) { types::Card.from_json("created_at" => wire) }
        assert_equal "Card.created_at: not an RFC 3339 instant: #{wire.inspect}", error.message
      end
  end

  def test_a_malformed_instant_in_a_nested_type_fails_the_outer_decode
    error = assert_raises(ArgumentError) { types::Card.from_json("creator" => { "created_at" => "soon" }) }

    assert_match(/\AUser\.created_at: /, error.message)
  end
end
