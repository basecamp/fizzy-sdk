# frozen_string_literal: true

require_relative "test_helper"
require "json"

# UpdateUser carries the avatar as the signed id of an upload, and a body with
# only one of name and avatar sends only that key: a blank name is a 422.
# Mirrors go/pkg/fizzy/users_avatar_test.go.
class UsersAvatarTest < Minitest::Test
  USER = { "id" => "u1", "name" => "Kevin", "role" => "member", "active" => true,
           "email_address" => "k@example.com", "created_at" => "2026-01-01T00:00:00Z",
           "url" => "https://fizzy.example/999/users/u1",
           "avatar_url" => "https://fizzy.example/999/users/u1/avatar" }.freeze

  # The body UpdateUser sends for +fields+, and the user it answers.
  def update(**fields)
    sent = []
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.patch("/999/users/u1") do |env|
        sent << env.body
        [ 200, { "Content-Type" => "application/json" }, JSON.generate(USER) ]
      end
    end
    config = Fizzy::Config.new(base_url: "https://fizzy.example")
    client = Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"),
      faraday: ->(f) { f.adapter :test, stubs })
    user = client.users.update(account_id: "999", user_id: "u1", **fields)
    stubs.verify_stubbed_calls
    assert_equal 1, sent.size
    [ JSON.parse(sent.first), user ]
  end

  def test_avatar_alone_sends_only_the_avatar
    body, user = update(avatar: "signed-123")
    assert_equal({ "avatar" => "signed-123" }, body)
    assert_equal "u1", user["id"]
  end

  def test_name_alone_sends_no_avatar
    body, = update(name: "Kevin")
    assert_equal({ "name" => "Kevin" }, body)
  end

  def test_both_send_both
    body, = update(name: "Kevin", avatar: "signed-123")
    assert_equal({ "name" => "Kevin", "avatar" => "signed-123" }, body)
  end
end
