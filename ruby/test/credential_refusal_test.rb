# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# A credential the transport cannot send must not reach the error. Net::HTTP
# refuses a header value carrying CR or LF with an ArgumentError that quotes
# the whole value, and sends a NUL as it is. The SDK refuses such a value
# first, as an auth error that names no value, keeps no cause, has no HTTP
# status (nothing was sent, so there is no 401 to refresh on) and sends
# nothing. Ported from basecamp/basecamp-sdk#1182.
class FizzyCredentialRefusalTest < Minitest::Test
  SECRET = "SECRETVALUE"
  MESSAGE = "auth strategy set a header that is not a valid header value"
  CAUSE = Exception.instance_method(:cause)

  # A listener on 127.0.0.1 that counts what it is sent and answers 200 [].
  class Listener
    attr_reader :requests

    def initialize
      @requests = 0
      @server = TCPServer.new("127.0.0.1", 0)
      @thread = Thread.new do
        loop do
          client = @server.accept
          @requests += 1
          nil while (line = client.gets) && line != "\r\n"
          client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n" \
            "Connection: close\r\n\r\n[]")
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

  class Provider
    include Fizzy::TokenProvider

    attr_reader :refreshes

    def initialize(token, refreshable: false)
      @token = token
      @refreshable = refreshable
      @refreshes = 0
    end

    def access_token = @token.respond_to?(:call) ? @token.call : @token
    def refreshable? = @refreshable
    def refresh = (@refreshes += 1) && true
  end

  class Recorder
    include Fizzy::Hooks

    attr_reader :starts, :ends

    def initialize
      @starts = 0
      @ends = []
    end

    def on_request_start(_info) = @starts += 1
    def on_request_end(_info, result) = @ends << result.error
  end

  def setup
    @listener = Listener.new
  end

  def teardown
    @listener.stop
  end

  def http(auth:, token_provider: nil, hooks: nil)
    config = Fizzy::Config.new(base_url: @listener.origin, timeout: 5, max_retries: 2, base_delay: 0.001,
      max_jitter: 0.001)
    Fizzy::Http.new(config: config, auth_strategy: auth, token_provider: token_provider, hooks: hooks)
  end

  def renderings(error)
    out = []
    seen = {}.compare_by_identity
    while error && !seen[error]
      seen[error] = true
      out << error.message << error.inspect << error.full_message(highlight: false) << error.backtrace.to_a.join("\n")
      out << error.hint.to_s if error.respond_to?(:hint)
      error = CAUSE.bind_call(error)
    end
    out.join("\n")
  end

  def assert_refused(error, name)
    assert_kind_of Fizzy::AuthError, error, name
    assert_equal MESSAGE, error.message, name
    assert_nil error.http_status, "#{name}: nothing was sent, so there is no status to report"
    assert_nil CAUSE.bind_call(error), "#{name}: the refusal keeps no cause"
    refute_includes renderings(error), SECRET, name
  end

  def strategies
    {
      "bearer LF" => Fizzy::BearerAuth.new(Provider.new("x\n#{SECRET}")),
      "bearer CR" => Fizzy::BearerAuth.new(Provider.new("x\r#{SECRET}")),
      "bearer NUL" => Fizzy::BearerAuth.new(Provider.new("x\0#{SECRET}")),
      "cookie CRLF" => Fizzy::CookieAuth.new("x\r\n#{SECRET}"),
      "cookie NUL" => Fizzy::CookieAuth.new("x\0#{SECRET}")
    }
  end

  def test_a_credential_the_transport_cannot_send_is_refused_without_its_value
    strategies.each do |name, auth|
      hooks = Recorder.new
      client = http(auth: auth, hooks: hooks)

      assert_refused assert_raises(Exception, name) { client.get("/999/boards.json") }, name
      assert_refused assert_raises(Exception, name) {
        client.post_raw("/999/uploads.json", body: "bytes", content_type: "application/octet-stream")
      }, "#{name}: raw"
      assert_equal hooks.starts, hooks.ends.size, "#{name}: every request start is paired with its end"
      hooks.ends.each { |seen| assert_refused seen, "#{name}: the hook's error" }
    end
    assert_equal 0, @listener.requests, "nothing was sent"
  end

  def test_a_refused_credential_is_not_refreshed_and_replayed
    provider = Provider.new("x\n#{SECRET}", refreshable: true)

    error = assert_raises(Exception) { http(auth: Fizzy::BearerAuth.new(provider), token_provider: provider).get("/999/boards.json") }

    assert_refused error, "bearer"
    assert_equal 0, provider.refreshes
    assert_equal 0, @listener.requests
  end

  # Only a header value the SDK refuses becomes the auth error: what a
  # provider raises on its own reaches the caller as it was.
  def test_a_providers_own_failure_passes_through
    failing = Class.new(StandardError)
    provider = Provider.new(-> { raise failing, "provider failed" })

    error = assert_raises(failing) { http(auth: Fizzy::BearerAuth.new(provider)).get("/999/boards.json") }

    assert_equal "provider failed", error.message
  end

  # A strategy may set an array, which Faraday joins; the joined value is judged.
  def test_an_array_value_is_judged_as_it_is_sent
    arrays = Class.new do
      include Fizzy::AuthStrategy

      def authenticate(headers) = headers["Cookie"] = [ "a=b", "c=x\0#{SECRET}" ]
    end
    assert_refused assert_raises(Exception) { http(auth: arrays.new).get("/999/boards.json") }, "array"
    assert_equal 0, @listener.requests
  end

  # Raised while the caller is rescuing something, the refusal still keeps no
  # cause: Ruby would otherwise attach the error being rescued.
  def test_the_refusal_takes_no_cause_from_the_callers_rescue
    client = http(auth: Fizzy::BearerAuth.new(Provider.new("x\n#{SECRET}")))
    error = begin
      raise ArgumentError, "the caller's own"
    rescue ArgumentError
      assert_raises(Exception) { client.get("/999/boards.json") }
    end
    assert_refused error, "under a rescue"
  end

  # A provider that fetches its token over Faraday and fails is a transport
  # failure of the request, mapped and scrubbed as it was before this check
  # moved: not a raw Faraday error carrying the provider's own request.
  def test_a_providers_faraday_failure_is_still_a_network_error
    provider = Provider.new(lambda {
      raise Faraday::ConnectionFailed.new("refused", { request: { headers: { "Authorization" => "Basic #{SECRET}" } } })
    })
    hooks = Recorder.new

    error = assert_raises(Fizzy::NetworkError) { http(auth: Fizzy::BearerAuth.new(provider), hooks: hooks).get("/999/boards.json") }

    refute_includes renderings(error), SECRET
    assert_equal hooks.starts, hooks.ends.size
  end

  def test_a_sendable_credential_is_sent
    response = http(auth: Fizzy::BearerAuth.new(Provider.new("abc"))).get("/999/boards.json")

    assert_equal 200, response.status
    assert_equal 1, @listener.requests
  end
end
