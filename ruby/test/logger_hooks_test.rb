# frozen_string_literal: true

require_relative "test_helper"
require "webmock"
require "logger"
require "stringio"

# LoggerHooks prints a request's method and URL on its start, end and retry lines, and
# a walk's page URL. A path segment that is not a literal of some route is a value the
# caller or the server chose (an account id, a card number, UnregisterDevice's push
# token), and a query is a server's cursor: each line prints the origin and the path
# with every such segment as *, and never the query.
class FizzyLoggerHooksTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  DEVICE_TOKEN = "fcm-TOKEN_abc:123"
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze

  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
    @log = StringIO.new
    # The message alone: a timestamp or pid could hold the digits refuted below.
    logger = Logger.new(@log, formatter: ->(_severity, _time, _progname, message) { "#{message}\n" })
    @client = Fizzy::Client.new(
      config: Fizzy::Config.new(base_url: BASE, base_delay: 0.001, max_jitter: 0.0),
      token_provider: Fizzy::StaticTokenProvider.new("t"),
      hooks: Fizzy::LoggerHooks.new(logger)
    )
  end

  def teardown
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def device_url = %r{\A#{BASE}/12345/devices/[^/?]+\z}

  def refute_token_logged
    [ DEVICE_TOKEN, "TOKEN_abc", "fcm-", "%3A123", ":123" ].each do |canary|
      refute_includes @log.string, canary
    end
  end

  def test_unregister_device_logs_no_push_token_on_start_end_retry_or_error
    stub_request(:delete, device_url)
      .to_return({ status: 503, body: "" }, { status: 204, body: "" },
                 { status: 503, body: "" }, { status: 503, body: "" }, { status: 503, body: "" })

    @client.devices.unregister(account_id: "12345", device_token: DEVICE_TOKEN)
    assert_raises(Fizzy::APIError) { @client.devices.unregister(account_id: "12345", device_token: DEVICE_TOKEN) }

    assert_match(/^HTTP DELETE #{Regexp.escape(BASE)}\/\*\/devices\/\* \(attempt 1\)$/, @log.string)
    assert_match(/Retrying DELETE #{Regexp.escape(BASE)}\/\*\/devices\/\* /, @log.string)
    assert_match(/HTTP DELETE #{Regexp.escape(BASE)}\/\*\/devices\/\* -> 204/, @log.string)
    assert_match(/HTTP DELETE #{Regexp.escape(BASE)}\/\*\/devices\/\* failed: /, @log.string)
    refute_token_logged
    refute_includes @log.string, "12345"
  end

  def test_a_walk_logs_no_query_or_value_segment
    stub_request(:get, "#{BASE}/999/boards.json")
      .to_return(status: 200, headers: JSON_HEADERS.merge(
        "Link" => "<#{BASE}/999/boards.json?page=2&cursor=cursor-secret-7f3a>; rel=\"next\""
      ), body: [ { id: "b1" } ].to_json)
    stub_request(:get, "#{BASE}/999/boards.json?page=2&cursor=cursor-secret-7f3a")
      .to_return(status: 200, headers: JSON_HEADERS, body: [ { id: "b2" } ].to_json)

    assert_equal %w[b1 b2], @client.boards.list(account_id: "999").map { |b| b["id"] }

    assert_includes @log.string, "HTTP GET #{BASE}/*/boards.json (attempt 1)"
    assert_includes @log.string, "Fetching page 2: #{BASE}/*/boards.json"
    refute_includes @log.string, "cursor-secret-7f3a"
    refute_includes @log.string, "page=2"
    refute_includes @log.string, "999"
  end

  # The generated set is openapi.json's, so a new route's literal is kept.
  def test_route_literals_are_openapis
    openapi = JSON.parse(File.read(File.expand_path("../../openapi.json", __dir__)))
    literals = openapi["paths"].keys.flat_map { |path| path.split("/") }
      .reject { |segment| segment.empty? || segment.include?("{") }.map { |segment| segment.delete_suffix(".json") }

    assert_equal literals.uniq.sort, Fizzy::Services::RouteLiterals::SEGMENTS
    assert_includes Fizzy::Services::RouteLiterals::SEGMENTS, "devices"
  end

  # Every literal segment of a route is kept, with its .json; anything else is *.
  def test_url_projection
    {
      "https://fizzy.do/999/devices/abc" => "https://fizzy.do/*/devices/*",
      "https://fizzy.do/999/boards/x7.json" => "https://fizzy.do/*/boards/*.json",
      "https://fizzy.do/session/magic_link.json?code=1#frag" => "https://fizzy.do/session/magic_link.json",
      "https://fizzy.do/my/access_tokens.json" => "https://fizzy.do/my/access_tokens.json",
      "http://localhost:3000/999/cards/42/comments.json" => "http://localhost:3000/*/cards/*/comments.json",
      "https://fizzy.do" => "https://fizzy.do",
      "https://user:pw@fizzy.do/999/boards.json" => "https://fizzy.do/*/boards.json",
      "not a url" => "an unparsable URL"
    }.each do |url, logged|
      assert_equal logged, Fizzy::LoggerHooks.loggable_url(url), url
    end
  end
end
