# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# The SDK's errors must not carry the credential the request was sent with.
# Faraday's raise_error middleware builds its status errors from the request
# env, Authorization or Cookie header and body included, and
# Faraday::Error#inspect renders that env; an app that logs or reports the
# SDK's error (Sentry and the like walk #cause, a debugger walks the ivars)
# would publish the token or the session cookie. Each case below raises
# through the real Faraday stack against a loopback listener and then walks
# everything reachable from the raised error: message, inspect, full_message,
# backtrace, its #cause and Ruby's own cause, and every instance variable,
# recursively.
class FizzyErrorScrubTest < Minitest::Test
  # Low-entropy on purpose: these are sentinels, and a secret scanner flags a
  # random-looking literal assigned to a name like TOKEN.
  TOKEN = "bearerbearerbearerbearer"
  SESSION = "sessionsessionsession"
  SECRETS = [ TOKEN, SESSION ].freeze

  # A listener on 127.0.0.1 that answers every request with the next of its
  # canned responses (the last one repeats).
  class Listener
    def initialize(responses)
      @responses = responses.dup
      @server = TCPServer.new("127.0.0.1", 0)
      @thread = Thread.new do
        loop do
          client = @server.accept
          length = 0
          while (line = client.gets) && line != "\r\n"
            length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
          end
          client.read(length) if length.positive?
          client.write(@responses.size > 1 ? @responses.shift : @responses.first)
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

  class Refreshing
    include Fizzy::TokenProvider

    def access_token = TOKEN
    def refreshable? = true
    def refresh = true
  end

  # An adapter that fails with the request env attached, as an adapter an app
  # names in Faraday.default_adapter may.
  class EnvCarryingAdapter < Faraday::Adapter
    def call(env)
      super
      raise Faraday::ConnectionFailed.new("refused", { status: nil, request: { headers: env.request_headers.to_h,
        body: env.request_body, url: env.url } })
    end
  end
  Faraday::Adapter.register_middleware(fizzy_scrub_env_carrying: EnvCarryingAdapter)

  # A transport failure wrapping an error raised while a request-bearing one
  # was being rescued: the wrapped error's own cause holds the request.
  class NestedFailureAdapter < Faraday::Adapter
    def call(env)
      super
      begin
        raise Faraday::ConnectionFailed.new("inner", { status: nil, request: { headers: env.request_headers.to_h } })
      rescue Faraday::ConnectionFailed
        begin
          raise IOError, "reset"
        rescue IOError => e
          raise Faraday::ConnectionFailed, e
        end
      end
    end
  end
  Faraday::Adapter.register_middleware(fizzy_scrub_nested: NestedFailureAdapter)

  def teardown
    @listeners&.each(&:stop)
  end

  def response(status, body = "{}")
    "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
      "Connection: close\r\n\r\n#{body}"
  end

  def listen(*statuses)
    (@listeners ||= []) << Listener.new(statuses.map { |s| response(s) })
    @listeners.last.origin
  end

  def auths
    { "bearer" => Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new(TOKEN)), "cookie" => Fizzy::CookieAuth.new(SESSION) }
  end

  def http(origin, auth:, token_provider: nil, max_retries: 1)
    config = Fizzy::Config.new(base_url: origin, timeout: 5, max_retries: max_retries, base_delay: 0.001,
      max_jitter: 0.001)
    Fizzy::Http.new(config: config, auth_strategy: auth, token_provider: token_provider)
  end

  # -- the walk --

  CAUSE = Exception.instance_method(:cause)

  def leaks(root)
    found = []
    seen = {}.compare_by_identity
    stack = [ [ root, "error" ] ]
    until stack.empty?
      obj, path = stack.pop
      next if obj.nil? || obj == true || obj == false || obj.is_a?(Numeric) || obj.is_a?(Symbol) || obj.is_a?(Module)
      next if seen.key?(obj)

      seen[obj] = true
      case obj
      when String
        SECRETS.each { |s| found << "#{path} contains #{s}" if obj.b.include?(s.b) }
        next
      when Exception
        stack << [ obj.message.to_s, "#{path}.message" ]
        stack << [ obj.inspect, "#{path}.inspect" ]
        stack << [ obj.full_message(highlight: false), "#{path}.full_message" ]
        stack << [ obj.detailed_message(highlight: false), "#{path}.detailed_message" ]
        stack << [ Array(obj.backtrace).join("\n"), "#{path}.backtrace" ]
        stack << [ obj.cause, "#{path}.cause" ]
        stack << [ CAUSE.bind_call(obj), "#{path}.(ruby cause)" ]
      when Hash
        obj.each_with_index { |(k, v), i| stack << [ k, "#{path}{key #{i}}" ] << [ v, "#{path}[#{k.inspect}]" ] }
      when Array
        obj.each_with_index { |v, i| stack << [ v, "#{path}[#{i}]" ] }
      when Struct
        obj.to_a.each_with_index { |v, i| stack << [ v, "#{path}.#{obj.members[i]}" ] }
      end
      stack << [ obj.to_s, "#{path}.to_s" ] if obj.is_a?(URI::Generic)
      obj.instance_variables.each { |iv| stack << [ obj.instance_variable_get(iv), "#{path}.#{iv}" ] }
    end
    found
  end

  def assert_scrubbed(error_class = Fizzy::Error, &block)
    error = assert_raises(error_class, &block)
    assert_empty leaks(error), "#{error.class}: #{error.message}"
    error
  end

  # The walk itself must see the leak it is for: a raw Faraday status error
  # holds the credential, so the test cannot pass for want of looking.
  def test_the_walk_finds_the_credential_in_a_faraday_status_error
    origin = listen(404)
    conn = Faraday.new { |f| f.response :raise_error }
    error = assert_raises(Faraday::ResourceNotFound) { conn.get("#{origin}/thing.json", nil, "Cookie" => "session_token=#{SESSION}") }

    refute_empty leaks(error)
  end

  # -- status errors --

  def test_get_status_errors
    { 400 => Fizzy::ValidationError, 401 => Fizzy::AuthError, 403 => Fizzy::ForbiddenError,
      404 => Fizzy::NotFoundError, 422 => Fizzy::ValidationError, 429 => Fizzy::RateLimitError,
      500 => Fizzy::APIError }.each do |status, klass|
      auths.each_value do |auth|
        origin = listen(status)
        assert_scrubbed(klass) { http(origin, auth: auth).get("/thing.json") }
      end
    end
  end

  def test_get_401_refreshed_then_failing_again
    origin = listen(401, 404)
    provider = Refreshing.new
    assert_scrubbed(Fizzy::NotFoundError) do
      http(origin, auth: Fizzy::BearerAuth.new(provider), token_provider: provider, max_retries: 3).get("/thing.json")
    end
  end

  # The replay after a refreshed 401 runs while the first 401 is being
  # rescued, so whatever the replay raises takes that 401 as its cause.
  def test_mutation_replayed_after_refresh
    origin = listen(401, 403)
    provider = Refreshing.new
    assert_scrubbed(Fizzy::ForbiddenError) do
      http(origin, auth: Fizzy::BearerAuth.new(provider), token_provider: provider).post("/thing.json", body: { a: 1 })
    end
  end

  def test_mutations
    auths.each_value do |auth|
      %i[post put patch].each do |verb|
        origin = listen(422)
        assert_scrubbed(Fizzy::ValidationError) { http(origin, auth: auth).public_send(verb, "/thing.json", body: { a: 1 }) }
      end
      origin = listen(404)
      assert_scrubbed(Fizzy::NotFoundError) { http(origin, auth: auth).delete("/thing.json") }
    end
  end

  def test_raw_body
    auths.each_value do |auth|
      origin = listen(404)
      assert_scrubbed(Fizzy::NotFoundError) do
        http(origin, auth: auth).post_raw("/thing.json", body: "bytes", content_type: "application/octet-stream")
      end
    end
  end

  def test_paginated_read
    auths.each_value do |auth|
      origin = listen(404)
      assert_scrubbed(Fizzy::NotFoundError) { http(origin, auth: auth).paginate("/thing.json").to_a }
    end
  end

  def test_client_service_call
    origin = listen(404)
    client = Fizzy.client(auth: Fizzy::CookieAuth.new(SESSION), base_url: origin)
    assert_scrubbed(Fizzy::NotFoundError) { client.boards.get(account_id: "999", board_id: "abc123") }
  end

  # -- a credential the transport refuses --

  # Net::HTTP refuses a header value carrying CR or LF with an ArgumentError
  # that quotes the value, so a token or session read with a stray newline
  # would reach the caller, and its logs, in the message.
  def test_a_credential_the_transport_refuses
    { Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new("x\n#{TOKEN}")) => "Bearer",
      Fizzy::CookieAuth.new("x\r#{SESSION}") => "Cookie" }.each do |auth, name|
      origin = listen(200)
      error = assert_scrubbed(Fizzy::AuthError) { http(origin, auth: auth).get("/thing.json") }
      assert_nil error.cause, name
    end
  end

  # -- transport failures --

  def test_transport_failure
    closed = TCPServer.new("127.0.0.1", 0)
    origin = "http://127.0.0.1:#{closed.addr[1]}"
    closed.close
    auths.each_value do |auth|
      assert_scrubbed(Fizzy::NetworkError) { http(origin, auth: auth).get("/thing.json") }
      assert_scrubbed(Fizzy::NetworkError) do
        http(origin, auth: auth).post_raw("/thing.json", body: "bytes", content_type: "application/octet-stream")
      end
    end
  end

  def test_transport_failure_carrying_the_request
    default = Faraday.default_adapter
    Faraday.default_adapter = :fizzy_scrub_env_carrying
    auths.each_value do |auth|
      error = assert_scrubbed(Fizzy::NetworkError) { http("http://127.0.0.1:1", auth: auth).get("/thing.json") }
      assert_kind_of Faraday::ConnectionFailed, error.cause, "the cause keeps its class"
      assert_equal "refused", error.cause.message, "and its message"
      assert_nil error.cause.response
      assert_scrubbed(Fizzy::NetworkError) { http("http://127.0.0.1:1", auth: auth).post("/thing.json", body: { a: 1 }) }
      assert_scrubbed(Fizzy::NetworkError) do
        http("http://127.0.0.1:1", auth: auth).post_raw("/thing.json", body: "bytes", content_type: "application/octet-stream")
      end
    end
  ensure
    Faraday.default_adapter = default
  end

  def test_transport_failure_wrapping_a_request_bearing_chain
    default = Faraday.default_adapter
    Faraday.default_adapter = :fizzy_scrub_nested
    auths.each_value do |auth|
      error = assert_scrubbed(Fizzy::NetworkError) { http("http://127.0.0.1:1", auth: auth).get("/thing.json") }
      assert_kind_of Faraday::ConnectionFailed, error.cause
      assert_equal "reset", error.cause.message
    end
  ensure
    Faraday.default_adapter = default
  end

  # The stand-in is built only for a Faraday error, so an error built before
  # Faraday is loaded (Zeitwerk loads Http, which requires it, on first use)
  # must not need it.
  def test_an_error_built_before_faraday_is_loaded
    lib = File.expand_path("../lib", __dir__)
    out = IO.popen([ RbConfig.ruby, "-I", lib, "-e", 'require "fizzy"; print Fizzy::UsageError.new("x").message' ],
      err: [ :child, :out ], &:read)
    assert_equal "x", out
  end
end
