# frozen_string_literal: true

# basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted".
#
# Operations answer Hashes, and a Hash's inspect shows every value: Ruby cannot
# redact one member of a plain Hash without changing what the operation returns.
# What the SDK itself renders is held here: the Fizzy::Types classes, whose
# inspect, to_s and pretty_print show each member marked x-fizzy-sensitive
# bearer: true as [REDACTED], and what the SDK hands its hooks and LoggerHooks,
# which never carries a bearer value.

require_relative "test_helper"
require "webmock"
require "logger"
require "pp"
require "stringio"

class FizzySensitiveRenderingTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  OPENAPI = JSON.parse(File.read(File.expand_path("../../openapi.json", __dir__), encoding: "UTF-8"))

  def teardown
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  # schema name => the JSON names of its members whose x-fizzy-sensitive says
  # bearer, the predicate every SDK's rendering keys on.
  def bearer_members
    OPENAPI.dig("components", "schemas").filter_map do |name, schema|
      members = (schema["properties"] || {}).select { |_, ps| ps.dig("x-fizzy-sensitive", "bearer") == true }.keys
      [ name, members ] unless members.empty?
    end.to_h
  end

  def type_for(name, values)
    type = Fizzy::Types.const_get(name, false)
    type.new(**type.members.to_h { |m| [ m, nil ] }.merge(values.transform_keys(&:to_sym)))
  end

  def test_every_type_with_a_bearer_member_renders_it_redacted
    checked = bearer_members.filter_map do |name, members|
      next unless Fizzy::Types.const_defined?(name, false)

      data = members.to_h { |m| [ m, "canary-#{name}-#{m}-7f3a" ] }
      value = type_for(name, data)
      [ value.inspect, value.to_s, "#{value}", value.pretty_inspect, [ value ].inspect, { "k" => value }.inspect,
        [ value ].pretty_inspect ].each do |text|
        members.each { |m| refute_includes text, data[m], "#{name}##{m} renders in #{text}" }
        assert_includes text, "[REDACTED]"
      end
      members.each do |m|
        assert_equal data[m], value.public_send(m), "#{name}##{m} lost its value"
        assert_equal data[m], value.to_wire[m], "#{name}##{m} lost its wire value"
        assert_includes value.to_json, data[m]
      end
      assert_equal value, type_for(name, data), "#{name} equality changed"
      name
    end

    # The spec's bearer members on the types Ruby generates: request bodies
    # named *Input are not generated (RegisterDeviceRequestContent and the
    # rest stand for them).
    assert_equal %w[AccessToken CreatePushSubscriptionRequestContent PendingAuthentication
                    RedeemMagicLinkRequestContent RegisterDeviceRequestContent SessionAuthorization Webhook].sort,
      checked.sort
  end

  def test_an_access_token_renders_its_token_redacted_and_the_rest_as_is
    token = Fizzy::Types::AccessToken.from_json("id" => "t1", "description" => "CLI", "permission" => "write",
      "token" => "fz-7f3a-secret")

    assert_equal '#<data Fizzy::Types::AccessToken id="t1", description="CLI", permission="write", ' \
      "created_at=nil, token=[REDACTED]>", token.inspect
    assert_equal "fz-7f3a-secret", token.token
  end

  def test_a_nil_or_empty_bearer_member_renders_as_itself
    assert_includes type_for("SessionAuthorization", "session_token" => nil).inspect, "session_token=nil"
    assert_includes type_for("SessionAuthorization", "session_token" => "").inspect, 'session_token=""'
  end

  # Only bearer members redact: a pii member that is not bearer (an email
  # address) renders as it did.
  def test_a_sensitive_member_that_is_not_bearer_renders_as_is
    request = type_for("CreateSessionRequestContent", "email_address" => "annie@example.com")

    assert_includes request.inspect, "annie@example.com"
    refute_includes request.inspect, "[REDACTED]"
  end

  # Every argument the SDK hands a hook, as a hook that logs it would render it,
  # with every error in the chain.
  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :lines

    def initialize = @lines = []
    def on_operation_start(info) = @lines << info.inspect
    def on_operation_end(info, result) = @lines << "#{info.inspect} #{result.inspect} #{chain(result.error)}"
    def on_request_start(info) = @lines << info.inspect
    def on_request_end(info, result) = @lines << "#{info.inspect} #{result.inspect} #{chain(result.error)}"
    def on_retry(info, attempt, error, delay) = @lines << "#{info.inspect} #{attempt} #{chain(error)} #{delay}"
    def on_paginate(url, page) = @lines << "#{url} #{page}"

    private

    def chain(error)
      error ? [ error.inspect, error.message, error.full_message(highlight: false), chain(error.cause) ].join(" ") : ""
    end
  end

  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  DEVICE_TOKEN = "apns-7f3a-secret"
  SESSION_TOKEN = "session-7f3a-secret"
  ACCESS_TOKEN = "fz-7f3a-secret"
  CODE = "MAGIC7F3A"
  CANARIES = [ DEVICE_TOKEN, SESSION_TOKEN, ACCESS_TOKEN, CODE ].freeze

  def test_hooks_and_logger_hooks_never_carry_a_bearer_value
    WebMock.enable!
    WebMock.disable_net_connect!
    log = StringIO.new
    recording = RecordingHooks.new
    hooks = Fizzy::ChainHooks.new(recording, Fizzy::LoggerHooks.new(Logger.new(log)))
    client = Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE, base_delay: 0.001, max_jitter: 0.0),
      token_provider: Fizzy::StaticTokenProvider.new("t"), hooks: hooks)
    stub_request(:post, "#{BASE}/12345/devices").with(body: hash_including("token" => DEVICE_TOKEN))
      .to_return({ status: 201, body: "" },
                 { status: 422, headers: JSON_HEADERS,
                   body: { error: "Validation failed", device: { token: DEVICE_TOKEN } }.to_json },
                 { status: 422, headers: JSON_HEADERS,
                   body: { token: [ "is invalid" ], device: { token: DEVICE_TOKEN } }.to_json })
    stub_request(:post, "#{BASE}/session/magic_link.json").with(body: { code: CODE }.to_json)
      .to_return(status: 200, headers: JSON_HEADERS,
                 body: { session_token: SESSION_TOKEN, requires_signup_completion: false }.to_json)
    stub_request(:post, "#{BASE}/my/access_tokens.json")
      .to_return(status: 201, headers: JSON_HEADERS,
                 body: { id: "t1", description: "CLI", permission: "write", token: ACCESS_TOKEN,
                         created_at: "2026-12-11T00:00:00Z" }.to_json)

    # Success: the push token goes out in the request body.
    client.devices.register(account_id: "12345", token: DEVICE_TOKEN, platform: "apple", name: "phone")
    # Failures: a 422 whose body carries the token, under the server's message
    # and under field errors.
    2.times do
      rejected = assert_raises(Fizzy::ValidationError) do
        client.devices.register(account_id: "12345", token: DEVICE_TOKEN, platform: "apple")
      end
      assert_equal 422, rejected.http_status
    end
    # Answers carrying a bearer value: a magic-link redeem (its code goes out
    # in the body) and an access token create.
    assert_equal SESSION_TOKEN, client.sessions.redeem_magic_link(code: CODE)["session_token"]
    assert_equal ACCESS_TOKEN,
      client.miscellaneous.create_access_token(description: "CLI", permission: "write")["token"]

    refute_empty log.string
    assert_operator recording.lines.size, :>=, 10
    [ log.string, *recording.lines ].each do |text|
      CANARIES.each { |canary| refute_includes text, canary }
    end
  end
end
