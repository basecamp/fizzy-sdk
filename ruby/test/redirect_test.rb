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
end
