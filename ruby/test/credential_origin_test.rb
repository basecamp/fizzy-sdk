# frozen_string_literal: true

require_relative "test_helper"
require_relative "redirect_test"
require "webmock"

# A raw call takes an absolute URL only on the configured base URL's origin: every
# request the default stack sends carries the client's credential, so one naming
# another origin is refused as a usage error before anything is sent, under every
# auth strategy, with request options or without. Two real listeners on 127.0.0.1
# (different ports, so different origins), so "nothing sent" is what Net::HTTP saw.
class FizzyCredentialOriginTest < Minitest::Test
  include WebMock::API
  Listener = FizzyRedirectTest::Listener

  BOARDS = [ { id: "abc123", name: "Board" } ].to_json

  def ok(body) = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"

  def teardown
    @listeners&.each(&:stop)
  end

  # WebMock on for one test only: the listener tests need the real Net::HTTP.
  def with_webmock
    WebMock.enable!
    WebMock.disable_net_connect!
    stub_request(:any, /.*/)
    yield
  ensure
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def listen(&respond)
    (@listeners ||= []) << Listener.new(&respond)
    @listeners.last
  end

  AUTHS = {
    "bearer" => -> { Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new("bearer-secret")) },
    "cookie" => -> { Fizzy::CookieAuth.new("session-secret") },
    "custom" => -> { FizzyRedirectTest::HeaderAuth.new }
  }.freeze

  def raw_calls(client, url)
    http = client.instance_variable_get(:@http)
    {
      "get" => -> { client.get(url) },
      "get with options" => -> { client.get(url, request_options: Fizzy::RequestOptions.new(headers: { "X-Tag" => "t" })) },
      "post" => -> { client.post(url, body: { a: 1 }) },
      "put" => -> { client.put(url, body: { a: 1 }) },
      "patch" => -> { client.patch(url, body: { a: 1 }) },
      "delete" => -> { client.delete(url) },
      "post_raw" => -> { client.post_raw(url, body: "bytes", content_type: "text/plain") },
      "paginate" => -> { client.paginate(url).to_a },
      "get_absolute" => -> { http.get_absolute(url) }
    }
  end

  AUTHS.each do |name, auth|
    define_method("test_a_raw_call_to_another_origin_is_refused_with_nothing_sent_#{name}") do
      foreign = listen { |_| ok(BOARDS) }
      api = listen { |_| ok(BOARDS) }
      client = Fizzy.client(auth: auth.call, base_url: api.origin)

      raw_calls(client, "#{foreign.origin}/999/boards.json?sig=1").each do |call, run|
        error = assert_raises(Fizzy::UsageError, call) { run.call }
        assert_equal "usage", error.code, call
        assert_includes error.message, foreign.origin, call
        refute_includes error.message, "sig=1", call
      end

      assert foreign.requests.empty?, "the foreign origin received #{foreign.requests.size} request(s)"
      assert api.requests.empty?
    end

    define_method("test_a_raw_call_to_the_api_origin_by_absolute_url_is_sent_with_the_credential_#{name}") do
      api = listen { |_| ok(BOARDS) }
      client = Fizzy.client(auth: auth.call, base_url: api.origin)

      client.get("#{api.origin}/999/boards.json")

      head = api.requests.pop
      assert_match(/\A(authorization: bearer bearer-secret|cookie: session_token=session-secret|x-api-key: custom-secret)\r?$/i,
        head.lines.find { |line| line.match?(/\A(authorization|cookie|x-api-key):/i) })
    end
  end

  def test_a_raw_call_to_a_foreign_https_origin_is_refused_with_nothing_sent
    with_webmock do
      AUTHS.each_value do |auth|
        client = Fizzy.client(auth: auth.call, base_url: "https://fizzy.do")
        raw_calls(client, "https://elsewhere.example/999/boards.json").each do |call, run|
          assert_raises(Fizzy::UsageError, call) { run.call }
        end
        assert_raises(Fizzy::UsageError) { client.get("HTTPS://ELSEWHERE.example/999/boards.json") }
      end

      assert_not_requested(:any, /.*/)
    end
  end

  def test_an_absolute_url_carrying_userinfo_is_refused
    with_webmock do
      client = Fizzy.client(access_token: "bearer-secret", base_url: "https://fizzy.do")

      error = assert_raises(Fizzy::UsageError) { client.get("https://user:hunter2@fizzy.do/999/boards.json") }

      refute_includes error.message, "hunter2"
      assert_not_requested(:any, /.*/)
    end
  end

  def test_plain_http_off_localhost_is_refused_without_echoing_the_url
    with_webmock do
      client = Fizzy.client(access_token: "bearer-secret", base_url: "https://fizzy.do")

      error = assert_raises(Fizzy::UsageError) { client.get("http://fizzy.do/999/boards.json?sig=secret") }

      assert_match(/HTTPS/, error.message)
      refute_includes error.message, "sig=secret"
      assert_not_requested(:any, /.*/)
    end
  end
end
