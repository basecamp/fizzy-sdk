# frozen_string_literal: true

require_relative "test_helper"

# MagicLinkFlow is pre-authentication bootstrap: through an app executor that
# delegates to a DefaultExecutor configured with the app's own auth strategy,
# the flow's requests must carry only the flow's own cookie, never the
# strategy's credential. Asserted on the wire, against a loopback server.
class FizzyMagicLinkFlowSkipAuthTest < Minitest::Test
  SESSION_SECRET = "session-secret"
  BEARER_SECRET = "bearer-secret"

  # The conformance loopback server, answering the flow's two steps and a board.
  class FlowServer < Fizzy::ExecutorConformance::LoopbackServer
    JSON = { "Content-Type" => "application/json" }.freeze

    def requests
      @mutex.synchronize { @requests.dup }
    end

    private

    def answer(request)
      case request[:target].split("?", 2).first
      when "/session.json"
        [ 201, JSON, '{"pending_authentication_token":"pend/1"}' ]
      when "/session/magic_link.json"
        [ 200, JSON, '{"session_token":"new-session","requires_signup_completion":false}' ]
      when "/1/boards/7.json"
        [ 200, JSON, '{"id":"7","name":"B"}' ]
      when "/1/unauthorized"
        [ 401, JSON, '{"error":"unauthorized"}' ]
      else
        super
      end
    end
  end

  class RefreshingProvider
    include Fizzy::TokenProvider

    attr_reader :refresh_count

    def initialize
      @refresh_count = 0
    end

    def access_token = "#{BEARER_SECRET}-#{@refresh_count}"
    def refreshable? = true

    def refresh
      @refresh_count += 1
      true
    end
  end

  def setup
    @server = FlowServer.new
    @config = Fizzy::Config.new(base_url: @server.base_url, base_delay: 0.001, max_jitter: 0.0)
  end

  def teardown
    @server&.stop
  end

  def strategies
    {
      cookie: Fizzy::CookieAuth.new(SESSION_SECRET),
      bearer: Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new(BEARER_SECRET))
    }
  end

  # An app executor that hands every request to the SDK's default executor.
  def app_executor(auth_strategy)
    default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: auth_strategy)
    ->(request) { default.call(request) }
  end

  def sole(items)
    assert_equal 1, items.size
    items.first
  end

  def lines(request, name) = request[:header_lines].select { |key, _| key == name }.map(&:last)

  def assert_no_ambient_credential(request, label)
    assert_empty lines(request, "authorization"), "#{label}: no Authorization"
    request[:header_lines].each do |name, value|
      refute_includes value, SESSION_SECRET, "#{label}: the session cookie leaked in #{name}"
      refute_includes value, BEARER_SECRET, "#{label}: the bearer token leaked in #{name}"
    end
  end

  # Each strategy its own test, so a leak under one is not hidden behind a failure under the other.
  { cookie: [ "cookie", "session_token=#{SESSION_SECRET}" ],
    bearer: [ "authorization", "Bearer #{BEARER_SECRET}" ] }.each do |label, (header, value)|
    define_method("test_a_fresh_flow_sends_only_its_own_cookie_under_#{label}_auth") do
      flow = Fizzy::MagicLinkFlow.new(base_url: @server.base_url, executor: app_executor(strategies.fetch(label)))

      assert_equal "pend/1", flow.create_session(email_address: "a@example.com")
      assert_equal "new-session", flow.redeem(code: "123456")["session_token"]

      create, redeem = @server.requests
      assert_equal "/session.json", create[:target]
      assert_no_ambient_credential(create, "#{label} start")
      assert_empty lines(create, "cookie"), "#{label}: start carries no Cookie"
      assert_equal "/session/magic_link.json", redeem[:target]
      assert_no_ambient_credential(redeem, "#{label} redeem")
      assert_equal [ "pending_authentication_token=pend%2F1" ], lines(redeem, "cookie"), "#{label}: redeem"
    end

    define_method("test_a_resumed_flow_sends_only_the_resumed_cookie_under_#{label}_auth") do
      flow = Fizzy::MagicLinkFlow.new(base_url: @server.base_url, executor: app_executor(strategies.fetch(label)),
        pending_token: "resumed")

      flow.redeem(code: "123456")

      redeem = sole(@server.requests)
      assert_no_ambient_credential(redeem, "#{label} resumed redeem")
      assert_equal [ "pending_authentication_token=resumed" ], lines(redeem, "cookie"), label.to_s
    end

    define_method("test_an_ordinary_call_through_the_same_executor_still_carries_the_#{label}_credential") do
      client = Fizzy::Client.new(config: @config, executor: app_executor(strategies.fetch(label)))

      client.boards.get(account_id: "1", board_id: "7")

      assert_equal [ value ], lines(sole(@server.requests), header), label.to_s
    end
  end

  # Every attempt of a retried skip_auth request goes out on its own cookie alone.
  def test_the_default_executor_skips_auth_on_every_retry_attempt
    default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: strategies.fetch(:cookie))
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{@server.base_url}/1/count/x",
      headers: { "Cookie" => "pending_authentication_token=p" }, idempotent: true, skip_auth: true)

    assert_equal 503, default.call(request).status

    attempts = @server.requests_for("/1/count/x")
    assert_operator attempts.size, :>, 1, "the 503 is retried"
    attempts.each do |attempt|
      assert_equal [ "pending_authentication_token=p" ], lines(attempt, "cookie")
      assert_no_ambient_credential(attempt, "retry attempt")
    end
  end

  # A streamed body takes the raw path, which skips auth too.
  def test_the_default_executor_skips_auth_on_a_streamed_body
    default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: strategies.fetch(:bearer))
    body = Fizzy::RequestBody.stream(length: 3) { StringIO.new("abc") }
    request = Fizzy::ExecutorRequest.new(method: "POST", url: "#{@server.base_url}/upload/x",
      headers: { "Cookie" => "pending_authentication_token=p", "Content-Type" => "text/plain" }, body: body,
      skip_auth: true)

    assert_equal 200, default.call(request).status

    sent = sole(@server.requests_for("/upload/x"))
    assert_equal "abc", sent[:body]
    assert_equal [ "pending_authentication_token=p" ], lines(sent, "cookie")
    assert_no_ambient_credential(sent, "streamed body")
  end

  def test_the_flow_marks_every_request_it_hands_an_executor_and_an_ordinary_call_does_not
    seen = []
    replies = [ { "pending_authentication_token" => "p" }, { "session_token" => "s" }, { "id" => "7" } ]
    executor = lambda do |request|
      seen << request
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Content-Type" => "application/json" },
        body: JSON.generate(replies.shift))
    end
    flow = Fizzy::MagicLinkFlow.new(base_url: @server.base_url, executor: executor)
    flow.create_session(email_address: "a@example.com")
    flow.redeem(code: "123456")
    Fizzy::Client.new(config: @config, executor: executor).boards.get(account_id: "1", board_id: "7")

    assert_equal [ true, true, false ], seen.map(&:skip_auth?)
    refute Fizzy::ExecutorRequest.new(method: "GET", url: "#{@server.base_url}/x").skip_auth?
  end

  # A 401 on a skip_auth request is the flow's answer, not the app's expired
  # credential: no token refresh, no replay carrying a refreshed token.
  def test_the_default_executor_neither_refreshes_nor_replays_a_skip_auth_401
    provider = RefreshingProvider.new
    default = Fizzy::DefaultExecutor.new(config: @config, token_provider: provider)
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{@server.base_url}/1/unauthorized",
      headers: { "Cookie" => "pending_authentication_token=p" }, idempotent: true, skip_auth: true)

    assert_equal 401, default.call(request).status
    assert_equal 0, provider.refresh_count
    sent = @server.requests_for("/1/unauthorized")
    assert_equal 1, sent.size
    assert_equal [ "pending_authentication_token=p" ], lines(sent.first, "cookie")
    assert_empty lines(sent.first, "authorization")
  end

  # The request's own Cookie is checked as a strategy's credential is: a value
  # carrying CR or LF is refused before anything is sent.
  def test_the_default_executor_refuses_an_unsendable_skip_auth_cookie
    default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: strategies.fetch(:cookie))
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{@server.base_url}/1/boards/7.json",
      headers: { "Cookie" => "pending_authentication_token=p\r\nX-Injected: 1" }, skip_auth: true)

    error = assert_raises(Fizzy::AuthError) { default.call(request) }
    assert_nil error.http_status
    assert_empty @server.requests
  end
end
