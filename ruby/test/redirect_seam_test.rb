# frozen_string_literal: true

require_relative "test_helper"
require_relative "redirect_test"

# The faraday: seam runs the app's block on the API connection, so an app can add
# middleware that follows redirects, and then a credential the auth strategy set (the
# session cookie, a custom header) goes wherever a Location points. Two checks keep
# that from being taken as an answer: a stack carrying a known redirect follower is
# refused when the client is built, before anything is sent; and a response that
# comes back from another origin than the request's (a follower under another name,
# an adapter that follows) fails the call rather than returning, after the send.
#
# faraday-follow_redirects and faraday_middleware are not in the bundle, so their
# middleware classes are stood in for here under their own names: the refusal
# matches by name, so the gem need not be loaded.
unless defined?(Faraday::FollowRedirects::Middleware)
  module Faraday
    module FollowRedirects
      class Middleware < Faraday::Middleware; end
    end
  end
  Faraday::Response.register_middleware(follow_redirects: Faraday::FollowRedirects::Middleware)
end

unless defined?(FaradayMiddleware::FollowRedirects)
  module FaradayMiddleware
    class FollowRedirects < Faraday::Middleware; end
  end
end

class FizzyRedirectSeamTest < Minitest::Test
  Listener = FizzyRedirectTest::Listener
  BOARD = FizzyRedirectTest::BOARD

  # A follower of the app's own, under a name that says nothing about redirects:
  # what no stack check can see by name.
  class Hopper < Faraday::Middleware
    def call(env)
      response = @app.call(env)
      location = response.headers["location"]
      if (300..399).cover?(response.status) && location
        hop = env.dup
        hop.url = URI.join(env.url.to_s, location)
        hop.body = nil
        hop.status = nil
        hop.response = nil
        hop.response_headers = nil
        @app.call(hop)
      else
        response
      end
    end
  end

  class TunedFollower < Faraday::FollowRedirects::Middleware; end

  class CountingProvider
    include Fizzy::TokenProvider

    attr_reader :refreshes

    def initialize = @refreshes = 0
    def access_token = "bearer-secret"
    def refreshable? = true

    def refresh
      @refreshes += 1
      true
    end
  end

  def ok(body) = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
  def found(location) = "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
  def status(code) = "HTTP/1.1 #{code} Status\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"

  def teardown
    @listeners&.each(&:stop)
  end

  def listen(&respond)
    (@listeners ||= []) << Listener.new(&respond)
    @listeners.last
  end

  {
    "follow_redirects_symbol" => ->(f) { f.response :follow_redirects },
    "follow_redirects_class" => ->(f) { f.use Faraday::FollowRedirects::Middleware, limit: 3 },
    "faraday_middleware" => ->(f) { f.use FaradayMiddleware::FollowRedirects },
    "subclass" => ->(f) { f.use TunedFollower },
    "outside_the_sdk_middleware" => ->(f) { f.builder.insert(0, Faraday::FollowRedirects::Middleware) },
    "adapter_slot" => ->(f) { f.adapter Faraday::FollowRedirects::Middleware }
  }.each do |name, hook|
    define_method("test_a_faraday_hook_adding_a_redirect_follower_is_refused_at_construction_#{name}") do
      error = assert_raises(Fizzy::UsageError) do
        Fizzy.client(auth: Fizzy::CookieAuth.new("session-secret"), base_url: "https://fizzy.do", faraday: hook)
      end

      assert_includes error.message, "redirect"
      refute_includes error.message, "session-secret"
    end
  end

  def test_magic_link_flow_refuses_a_redirect_follower_at_construction
    assert_raises(Fizzy::UsageError) do
      Fizzy::MagicLinkFlow.new(base_url: "https://fizzy.do", faraday: ->(f) { f.response :follow_redirects })
    end
  end

  def test_a_faraday_hook_adding_other_middleware_is_still_taken
    client = Fizzy.client(auth: Fizzy::CookieAuth.new("session-secret"), base_url: "https://fizzy.do",
      faraday: ->(f) { f.use Hopper })

    assert_kind_of Fizzy::Client, client
  end

  {
    "cookie" => -> { Fizzy::CookieAuth.new("session-secret") },
    "bearer" => -> { Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new("bearer-secret")) }
  }.each do |name, auth|
    define_method("test_a_response_from_another_origin_fails_the_call_#{name}") do
      foreign = listen { |_| ok(BOARD) }
      api = listen { |_| found("#{foreign.origin}/collect?sig=1") }
      client = Fizzy.client(auth: auth.call, base_url: api.origin, faraday: ->(f) { f.use Hopper })

      error = assert_raises(Fizzy::UsageError) { client.boards.get(account_id: "999", board_id: "abc123") }

      assert_equal 1, api.requests.size, "a refused answer is not retried"
      assert_equal 1, foreign.requests.size
      assert_includes error.message, foreign.origin
      refute_includes error.message, "/collect"
      refute_includes error.message, "sig=1"
      refute error.retryable?
    end
  end

  # A foreign status error is refused before it is mapped: a foreign 401 does not
  # refresh the token or replay, a foreign 503 is not retried.
  { "401" => 401, "503" => 503, "404" => 404 }.each do |name, code|
    define_method("test_a_status_error_from_another_origin_fails_the_call_unmapped_#{name}") do
      foreign = listen { |_| status(code) }
      api = listen { |_| found("#{foreign.origin}/collect") }
      provider = CountingProvider.new
      client = Fizzy.client(auth: Fizzy::BearerAuth.new(provider), base_url: api.origin,
        faraday: ->(f) { f.use Hopper })

      error = assert_raises(Fizzy::UsageError) { client.boards.get(account_id: "999", board_id: "abc123") }

      assert_equal 1, api.requests.size
      assert_equal 1, foreign.requests.size
      assert_equal 0, provider.refreshes
      assert_includes error.message, foreign.origin
      refute_includes error.message, "/collect"
    end
  end

  # A token provider that fetches its token over Faraday from another origin
  # (an identity host) can fail with that origin's URL in the error. Nothing was
  # sent to the API, so that is no foreign answer: it maps as any status error,
  # here a retryable 503, and is not refused as one.
  class FailingProvider
    include Fizzy::TokenProvider

    attr_reader :calls

    def initialize = @calls = 0
    def refreshable? = false

    def access_token
      @calls += 1
      raise Faraday::ServerError.new("identity host down",
        { status: 503, headers: {}, body: "", request: { method: :post, url: URI("https://identity.example/token") } })
    end
  end

  {
    "json" => ->(http) { http.get("/999/boards/abc123.json") },
    "raw" => ->(http) { http.post_raw("/999/uploads.json", body: "bytes", content_type: "application/octet-stream") }
  }.each do |name, call|
    define_method("test_a_token_providers_own_faraday_failure_is_not_a_foreign_answer_#{name}") do
      api = listen { |_| ok(BOARD) }
      provider = FailingProvider.new
      config = Fizzy::Config.new(base_url: api.origin, timeout: 5, max_retries: 2, base_delay: 0.001,
        max_jitter: 0.001)
      http = Fizzy::Http.new(config: config, auth_strategy: Fizzy::BearerAuth.new(provider), token_provider: provider)

      error = assert_raises(Fizzy::Error) { call.call(http) }

      refute_kind_of Fizzy::UsageError, error
      assert_equal 503, error.http_status
      assert_equal 0, api.requests.size
      assert_equal(name == "json" ? 2 : 1, provider.calls, "retried as a 503 is, where the request retries")
    end
  end

  def test_a_raw_request_answered_from_another_origin_fails_the_call
    foreign = listen { |_| ok(BOARD) }
    api = listen { |_| found("#{foreign.origin}/collect") }
    client = Fizzy.client(auth: Fizzy::CookieAuth.new("session-secret"), base_url: api.origin,
      faraday: ->(f) { f.use Hopper })

    error = assert_raises(Fizzy::UsageError) do
      client.http.post_raw("/999/uploads.json", body: "bytes", content_type: "application/octet-stream")
    end

    assert_includes error.message, foreign.origin
  end

  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :ends

    def initialize = @ends = []
    def on_request_end(_info, result) = @ends << result
  end

  def test_on_request_end_sees_the_refusal
    foreign = listen { |_| ok(BOARD) }
    api = listen { |_| found("#{foreign.origin}/collect") }
    hooks = RecordingHooks.new
    client = Fizzy.client(auth: Fizzy::CookieAuth.new("session-secret"), base_url: api.origin, hooks: hooks,
      faraday: ->(f) { f.use Hopper })

    assert_raises(Fizzy::UsageError) { client.boards.get(account_id: "999", board_id: "abc123") }

    assert_equal 1, hooks.ends.size
    assert_kind_of Fizzy::UsageError, hooks.ends.first.error
  end

  # Following on the request's own origin is the app's business, and still answers.
  def test_a_response_from_the_requests_own_origin_is_taken
    api = listen { |head| head.include?("/landed") ? ok(BOARD) : found("/landed") }
    client = Fizzy.client(auth: Fizzy::CookieAuth.new("session-secret"), base_url: api.origin,
      faraday: ->(f) { f.use Hopper })

    board = client.boards.get(account_id: "999", board_id: "abc123")

    assert_equal "abc123", board["id"]
    assert_equal 2, api.requests.size
  end
end
