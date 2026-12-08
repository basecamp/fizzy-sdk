# frozen_string_literal: true

require_relative "test_helper"
require "json"

# UpdateBoard (x-fizzy-no-content-success): Fizzy answers 200 with the board,
# or 204 with no body when the update removes the caller's own access to the
# board (boards_controller#update, head :no_content). The 204 is a success
# that returns nil; only a 204 does, so a 200 with no body still fails to
# decode rather than reading as "no board".
class BoardsUpdateNoContentTest < Minitest::Test
  BASE = "https://fizzy.do"
  BOARD = { "id" => "42", "name" => "Renamed", "all_access" => true }.freeze

  def setup
    @stubs = Faraday::Adapter::Test::Stubs.new
    @client = Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE), token_provider: Fizzy::StaticTokenProvider.new("t"))
    config = Fizzy::Config.new(base_url: BASE, max_retries: 0, base_delay: 0.0, max_jitter: 0.0)
    http = Fizzy::Http.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("token"))
    stubs = @stubs
    http.instance_variable_set(:@faraday, Faraday.new(url: BASE) { |f|
      f.request :json
      f.response :raise_error
      f.adapter :test, stubs
    })
    @client.instance_variable_set(:@http, http)
  end

  def test_update_board_200_returns_the_decoded_board
    sent = nil
    @stubs.patch("/999/boards/42") do |env|
      sent = JSON.parse(env.body)
      [ 200, { "Content-Type" => "application/json" }, JSON.generate(BOARD) ]
    end

    board = @client.boards.update(account_id: "999", board_id: 42, name: "Renamed")

    assert_equal({ "name" => "Renamed" }, sent)
    assert_equal BOARD, board
  end

  def test_update_board_204_with_an_empty_body_returns_nil_without_error
    sent = nil
    @stubs.patch("/999/boards/42") do |env|
      sent = JSON.parse(env.body)
      [ 204, {}, "" ]
    end

    board = @client.boards.update(account_id: "999", board_id: 42, all_access: false, user_ids: [ "7" ])

    assert_nil board
    assert_equal({ "all_access" => false, "user_ids" => [ "7" ] }, sent)
    @stubs.verify_stubbed_calls
  end

  def test_update_board_200_with_an_empty_body_is_still_a_decode_error
    @stubs.patch("/999/boards/42") { [ 200, { "Content-Type" => "application/json" }, "" ] }

    assert_raises(JSON::ParserError) { @client.boards.update(account_id: "999", board_id: 42, name: "Renamed") }
  end
end
