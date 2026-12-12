# frozen_string_literal: true

require_relative "test_helper"
require "socket"
require "json"

# A redirect off the Fizzy origin is refused with nothing sent there, so no credential the
# auth strategy set -- Authorization, Cookie, or a header of the caller's own -- can follow
# it. Faraday's default stack follows no redirect at all; what this pins is that a
# cross-origin 3xx is an error rather than an empty success. Two real listeners on
# 127.0.0.1, so the redirect is the one Net::HTTP sees.
class FizzyRedirectTest < Minitest::Test
  class HeaderAuth
    include Fizzy::AuthStrategy

    def authenticate(headers)
      headers["X-Api-Key"] = "custom-secret"
    end
  end

  # A listener that records each request head it is sent and answers it with the block.
  class Listener
    attr_reader :requests

    def initialize(&respond)
      @server = TCPServer.new("127.0.0.1", 0)
      @requests = Queue.new
      @thread = Thread.new do
        loop do
          client = @server.accept
          head = +""
          while (line = client.gets) && line != "\r\n"
            head << line
          end
          length = head[/^content-length:\s*(\d+)/i, 1].to_i
          client.read(length) if length.positive?
          @requests << head
          client.write(respond.call(head))
          client.close
        end
      rescue IOError, Errno::EBADF
        nil
      end
    end

    def origin = "http://127.0.0.1:#{@server.addr[1]}"

    def stop
      @server.close
      @thread.join(1)
    end
  end

  BOARD = { id: "abc123", name: "Board", all_access: true, created_at: "2026-01-01T00:00:00Z",
            url: "https://fizzy.do/999/boards/abc123" }.to_json

  def ok(body) = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
  def found(location) = "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

  def redirect(status, location, request_id)
    "HTTP/1.1 #{status} Redirect\r\nLocation: #{location}\r\nX-Request-Id: #{request_id}\r\n" \
      "Content-Length: 0\r\nConnection: close\r\n\r\n"
  end

  def targets(listener) = listener.requests.size.times.map { listener.requests.pop.lines.first.split(" ")[0, 2].join(" ") }

  def teardown
    @listeners&.each(&:stop)
  end

  def listen(&respond)
    (@listeners ||= []) << Listener.new(&respond)
    @listeners.last
  end

  {
    "bearer" => -> { Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new("bearer-secret")) },
    "cookie" => -> { Fizzy::CookieAuth.new("session-secret") },
    "custom" => -> { HeaderAuth.new }
  }.each do |name, auth|
    define_method("test_a_redirect_off_the_origin_is_refused_with_nothing_sent_there_#{name}") do
      foreign = listen { |_| ok(BOARD) }
      api = listen { |_| found("#{foreign.origin}/collect?sig=1") }
      client = Fizzy.client(auth: auth.call, base_url: api.origin)

      error = assert_raises(Fizzy::UsageError) { client.boards.get(account_id: "999", board_id: "abc123") }

      assert foreign.requests.empty?, "the foreign origin received #{foreign.requests.size} request(s)"
      assert_equal 1, api.requests.size, "a refused redirect is not retried"
      assert_includes error.message, foreign.origin
      refute_includes error.message, "/collect"
      refute error.retryable?
    end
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
    client = Fizzy.client(auth: HeaderAuth.new, base_url: api.origin, hooks: hooks)

    assert_raises(Fizzy::UsageError) { client.boards.get(account_id: "999", board_id: "abc123") }

    assert_equal 1, hooks.ends.size
    assert_kind_of Fizzy::UsageError, hooks.ends.first.error
  end

  def test_origin_of_a_scheme_with_no_default_port_has_no_trailing_colon
    assert_equal "custom://evil.com", Fizzy::Security.origin("custom://evil.com/secret")
    assert_equal "http://[::1]:8080", Fizzy::Security.origin("http://[::1]:8080/collect")
  end

  def test_a_same_origin_redirect_carrying_userinfo_is_refused
    api = nil
    api = listen { |_| found(api.origin.sub("http://", "http://user:hunter2@") + "/moved") }
    client = Fizzy.client(auth: HeaderAuth.new, base_url: api.origin)

    error = assert_raises(Fizzy::UsageError) { client.boards.delete(account_id: "999", board_id: "abc123") }

    assert_equal 1, api.requests.size
    refute_includes error.message, "hunter2"
  end

  # basecamp-sdk SPEC §13 "Redirect Handling": a redirect answering a write is never
  # followed, on any origin. Faraday follows nothing; what these pin is that the write's
  # same-origin 3xx is the call's api_error, carrying its status and request id, rather
  # than an empty success, and that it is sent once, even where the method or the
  # operation is retried on a 5xx. A 307 or 308 would resend the body to the Location;
  # a 301, 302 or 303 would become a GET whose 200 reads as the write's answer.
  LANDED = "/999/boards/landed.json"

  {
    "patch_302" => [ 302, "PATCH /999/boards/abc123",
                     ->(c) { c.boards.update(account_id: "999", board_id: "abc123", name: "Renamed") } ],
    "post_307" => [ 307, "POST /999/boards.json", ->(c) { c.boards.create(account_id: "999", name: "New") } ],
    "put_308" => [ 308, "PUT /999/boards/abc123.json", ->(c) { c.put("/999/boards/abc123.json", body: { name: "x" }) } ],
    "delete_301" => [ 301, "DELETE /999/boards/abc123",
                      ->(c) { c.boards.delete(account_id: "999", board_id: "abc123") } ],
    "retried_post_303" => [ 303, "POST /999/boards.json",
                            ->(c) { c.post("/999/boards.json", body: { name: "x" }, retryable: true) } ]
  }.each do |name, (status, sent, call)|
    define_method("test_a_same_origin_redirect_of_a_write_is_its_api_error_and_never_followed_#{name}") do
      api = listen { |head| head.include?(LANDED) ? ok(BOARD) : redirect(status, LANDED, "req-#{status}") }
      client = Fizzy.client(auth: HeaderAuth.new, base_url: api.origin)

      error = assert_raises(Fizzy::APIError) { call.call(client) }

      assert_equal [ sent ], targets(api), "sent once, and nothing sent to the Location"
      assert_equal "api_error", error.code
      assert_equal status, error.http_status
      assert_equal "req-#{status}", error.request_id
      refute error.retryable?
      assert_includes error.message, "Redirect (HTTP #{status}) to #{api.origin} not followed"
      refute_includes error.message, "landed"
    end
  end

  def test_on_request_end_sees_a_writes_redirect_as_its_error
    api = listen { |_| redirect(302, LANDED, "req-302") }
    hooks = RecordingHooks.new
    client = Fizzy.client(auth: HeaderAuth.new, base_url: api.origin, hooks: hooks)

    assert_raises(Fizzy::APIError) { client.boards.update(account_id: "999", board_id: "abc123", name: "Renamed") }

    assert_equal 1, hooks.ends.size
    assert_equal 302, hooks.ends.first.status_code
    assert_kind_of Fizzy::APIError, hooks.ends.first.error
  end

  # The off-origin and userinfo refusals come first, for a write as for a read: a write
  # redirected off the origin is still the usage refusal, with nothing sent there.
  def test_a_write_redirected_off_the_origin_is_still_the_usage_refusal
    foreign = listen { |_| ok(BOARD) }
    api = listen { |_| redirect(307, "#{foreign.origin}/collect?sig=1", "req-307") }
    client = Fizzy.client(auth: HeaderAuth.new, base_url: api.origin)

    error = assert_raises(Fizzy::UsageError) { client.boards.create(account_id: "999", name: "New") }

    assert foreign.requests.empty?
    assert_equal 1, api.requests.size
    assert_includes error.message, foreign.origin
  end

  def default_executor_for_fizzy
    Fizzy::DefaultExecutor.new(config: Fizzy::Config.new(base_url: "https://fizzy.do"), auth_strategy: HeaderAuth.new)
  end

  def executor_request(method, url, body: nil)
    Fizzy::ExecutorRequest.new(method: method, url: url, headers: { "Accept" => "application/json" }.freeze,
      body: body && Fizzy::RequestBody.bytes(body, content_type: "application/json"), idempotent: method != "POST",
      request_options: Fizzy::RequestOptions::EMPTY)
  end

  # DefaultExecutor hands every status back: a write's redirect is its answer, returned
  # as the 3xx after one send, never followed.
  def test_the_default_executor_returns_a_writes_redirect_unfollowed
    api = listen { |head| head.include?(LANDED) ? ok(BOARD) : redirect(307, LANDED, "req-307") }

    response = default_executor_for_fizzy.call(executor_request("PUT", "#{api.origin}/999/boards/abc123.json",
      body: '{"name":"x"}'))

    assert_equal 307, response.status
    assert_equal "req-307", response.headers.find { |k, _| k.to_s.casecmp?("X-Request-Id") }&.last
    assert_equal [ "PUT /999/boards/abc123.json" ], targets(api)
    assert_equal "#{api.origin}/999/boards/abc123.json", response.url, "the URL Faraday sent the write to"
  end

  # A caller's retry policy that lists a 3xx does not make a write's redirect retryable:
  # the 3xx answering any method but GET or HEAD is terminal, sent once and returned
  # as it was.
  {
    "patch_302" => [ "PATCH", 302, "/999/boards/abc123" ],
    "put_307" => [ "PUT", 307, "/999/boards/abc123.json" ]
  }.each do |name, (method, status, path)|
    define_method("test_a_writes_redirect_is_not_retried_under_a_policy_listing_it_#{name}") do
      api = listen { |head| head.include?(LANDED) ? ok(BOARD) : redirect(status, LANDED, "req-#{status}") }
      policy = Fizzy::RetryPolicy.new(max_attempts: 3, retry_on: [ 302, 307, 503 ], base_delay_ms: 1,
        backoff: "constant")
      request = executor_request(method, "#{api.origin}#{path}", body: '{"name":"x"}').with(idempotent: true,
        retry_policy: policy)

      response = default_executor_for_fizzy.call(request)

      assert_equal status, response.status
      assert_equal [ "#{method} #{path}" ], targets(api), "sent once, and nothing sent to the Location"
    end
  end

  # A loopback request is held to its own starting loopback origin, never the base
  # URL's: one redirected to the API origin is refused, whether it is the first request
  # or the next hop a wrapper sent on loopback after following a loopback redirect.
  def test_the_default_executor_refuses_a_loopback_request_redirected_to_the_api_origin
    api = listen { |head| head.include?("/second") ? found("https://fizzy.do/999/boards/abc123.json") : found("/second") }
    executor = default_executor_for_fizzy

    first = executor.call(executor_request("GET", "#{api.origin}/first"))
    location = first.headers.find { |name, _| name.to_s.casecmp?("Location") }&.last
    hop = assert_raises(Fizzy::UsageError) do
      executor.call(executor_request("GET", URI.join("#{api.origin}/first", location).to_s))
    end
    direct = assert_raises(Fizzy::UsageError) do
      executor.call(executor_request("PATCH", "#{api.origin}/second", body: '{"name":"x"}'))
    end

    assert_equal 302, first.status
    assert_includes hop.message, "https://fizzy.do"
    assert_includes direct.message, "https://fizzy.do"
    assert_equal [ "GET /first", "GET /second", "PATCH /second" ], targets(api)
  end

  # The executor conformance suite serves its cases from 127.0.0.1 to a DefaultExecutor
  # configured for the real API. A redirect on that localhost URL's own origin comes back
  # as the answer; one leaving it is still refused.
  def test_the_default_executor_takes_a_redirect_on_a_localhost_requests_own_origin
    foreign = listen { |_| ok(BOARD) }
    api = listen { |head| head.include?("/elsewhere") ? found("#{foreign.origin}/collect") : found("/999/target?sig=1") }
    executor = default_executor_for_fizzy

    response = executor.call(executor_request("GET", "#{api.origin}/999/boards/abc123.json"))
    error = assert_raises(Fizzy::UsageError) { executor.call(executor_request("GET", "#{api.origin}/elsewhere")) }

    assert_equal 302, response.status
    assert_includes error.message, foreign.origin
    assert foreign.requests.empty?
  end
end
