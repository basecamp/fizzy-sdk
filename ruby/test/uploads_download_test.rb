# frozen_string_literal: true

require_relative "test_helper"
require "socket"
require "zlib"
require "stringio"

# The two-hop download (README "Downloads"), against real listeners on
# 127.0.0.1 and the transports the SDK builds by default. Mirrors
# go/pkg/fizzy/download_test.go.
class UploadsDownloadTest < Minitest::Test
  SIGNED = "/rails/active_storage/disk/TOKEN/report.pdf?X-Amz-Signature=SECRET123"
  PDF = "%PDF-1.7\n"

  # A listener serving each connection on its own thread. The handler gets
  # the socket after the request line and headers were read, and owns the
  # answer.
  class Listener
    Seen = Struct.new(:method, :target, :headers)

    def initialize(&handler)
      @server = TCPServer.new("127.0.0.1", 0)
      @seen = Queue.new
      @threads = Queue.new
      @acceptor = Thread.new do
        loop do
          socket = @server.accept
          @threads << Thread.new(socket) { |s| serve(s, handler) }
        end
      rescue IOError, SystemCallError
        nil
      end
    end

    def origin = "http://127.0.0.1:#{@server.addr[1]}"

    def seen
      list = []
      list << @seen.pop until @seen.empty?
      list.each { |s| @seen << s }
      list
    end

    def stop
      @server.close
      @acceptor.join(1)
      until @threads.empty?
        thread = @threads.pop
        thread.kill
        thread.join(1)
      end
    end

    private

    def serve(socket, handler)
      line = socket.gets
      if line
        method, target, = line.split(" ")
        headers = {}
        while (header = socket.gets) && header != "\r\n"
          name, value = header.chomp.split(":", 2)
          headers[name.downcase] = value.to_s.strip
        end
        @seen << Seen.new(method, target, headers)
        handler.call(socket, target, @seen.size)
      end
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close unless socket.closed?
    end
  end

  # Records what the hooks see.
  class Recorder
    include Fizzy::Hooks

    attr_reader :starts, :ends, :retries

    def initialize
      @starts = []
      @ends = []
      @retries = []
    end

    def on_request_start(info) = @starts << "#{info.method} #{info.url}"
    def on_request_end(info, result) = @ends << [ info.url, result ]
    def on_retry(info, attempt, error, delay) = @retries << [ info.url, attempt, error, delay ]
  end

  # An executor answering from a script and recording what it was handed.
  class ScriptedExecutor
    attr_reader :requests

    def initialize(*replies)
      @replies = replies
      @requests = []
    end

    def call(request)
      @requests << request
      @replies.shift
    end
  end

  def sole(items)
    assert_equal 1, items.size, "expected one, got #{items.size}"
    items.first
  end

  def listen(&handler)
    (@listeners ||= []) << Listener.new(&handler)
    @listeners.last
  end

  def teardown
    @listeners&.each(&:stop)
  end

  def respond(socket, status, body = "", headers = {})
    head = { "Content-Length" => body.bytesize.to_s, "Connection" => "close" }.merge(headers)
    socket.write("HTTP/1.1 #{status} X\r\n#{head.map { |k, v| "#{k}: #{v}\r\n" }.join}\r\n#{body}")
  end

  def redirect(socket, location, status = 302)
    respond(socket, status, "", "Location" => location)
  end

  def client(origin, max_retries: 3, timeout: 30, stall: nil, auth: nil, hooks: nil, **options)
    config = Fizzy::Config.new(base_url: origin, max_retries: max_retries, base_delay: 0.0, max_jitter: 0.0,
      timeout: timeout)
    credentials = auth ? { auth_strategy: auth } : { token_provider: Fizzy::StaticTokenProvider.new("secret-token") }
    client = Fizzy::Client.new(config: config, hooks: hooks, **credentials, **options)
    client.http.send(:override_storage_timeouts, stall: stall) if stall
    client
  end

  # A storage listener answering the PDF, and an API listener redirecting to it.
  def two_hops(api_status: 302)
    storage = listen { |s, _, _| respond(s, 200, PDF, "Content-Type" => "application/pdf") }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}", api_status) }
    [ api, storage ]
  end

  def test_follows_the_redirect_without_credentials
    api, storage = two_hops
    hooks = Recorder.new
    result = client(api.origin, hooks: hooks).uploads.download("/999/blobs/abc/q3%20report.pdf")
    body = result.body.read
    result.body.close

    assert_equal PDF, body
    assert_equal "application/pdf", result.content_type
    assert_equal 9, result.content_length
    assert_equal "q3 report.pdf", result.filename

    hop1 = sole(api.seen)
    assert_equal [ "GET", "/999/blobs/abc/q3%20report.pdf" ], [ hop1.method, hop1.target ]
    assert_equal "Bearer secret-token", hop1.headers["authorization"]
    assert_match(/\Afizzy-sdk-ruby/, hop1.headers["user-agent"])
    %w[accept content-type cache-control if-none-match].each { |h| assert_nil hop1.headers[h], "hop 1 sent #{h}" }

    hop2 = sole(storage.seen)
    assert_equal SIGNED, hop2.target
    assert_match(/\Afizzy-sdk-ruby/, hop2.headers["user-agent"])
    %w[authorization cookie accept].each { |h| assert_nil hop2.headers[h], "hop 2 sent #{h}" }

    assert_equal [ "GET #{api.origin}" ], hooks.starts, "the hooks see hop 1 alone, at its origin"
    assert_equal 1, hooks.ends.size
  end

  def test_every_redirect_status_is_followed
    [ 301, 302, 303, 307, 308 ].each do |status|
      api, storage = two_hops(api_status: status)
      client(api.origin).uploads.download("/f/a.pdf") { |file| assert_equal PDF, file.body.read }
      assert_equal 1, storage.seen.size, "a #{status} is followed"
    end
  end

  def test_rewrites_an_absolute_url_onto_the_api_origin
    api, = two_hops
    client(api.origin).uploads.download("https://elsewhere.example:8443/999/f/a%2Fb.pdf?b=2&a=1&a=3&x=%20#frag") do |file|
      assert_equal "download", file.filename, "a segment decoding to a slash names no file"
    end

    assert_equal "/999/f/a%2Fb.pdf?b=2&a=1&a=3&x=%20", sole(api.seen).target, "path and query kept as written"
  end

  def test_hop2_sends_the_signed_query_as_written
    signed = "/k/report.pdf?b=2&a=1&a=3&sig=%2F%2B~&empty="
    storage = listen { |s, _, _| respond(s, 200, PDF) }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{signed}") }
    client(api.origin).uploads.download("/f/a.pdf") { |file| assert_equal PDF, file.body.read }
    assert_equal signed, sole(storage.seen).target
  end

  def test_refuses_a_bad_url_before_any_request
    api, = two_hops
    downloads = client(api.origin).uploads
    {
      "" => "download URL is required",
      nil => "download URL is required",
      "//evil.example/x" => "download URL must be a path or an absolute http or https URL",
      "relative/path" => "download URL must be a path or an absolute http or https URL",
      "ftp://host/x" => "download URL must be a path or an absolute http or https URL",
      "mailto:a@b" => "download URL must be a path or an absolute http or https URL",
      "https:///nohost" => "download URL must be a path or an absolute http or https URL",
      "/a b" => "download URL does not parse"
    }.each do |url, message|
      error = assert_raises(Fizzy::UsageError, url.inspect) { downloads.download(url) }
      assert_equal message, error.message
    end
    assert_empty api.seen
  end

  def test_returns_a_direct_answer_as_the_file
    api = listen { |s, _, _| respond(s, 200, "notes body", "Content-Type" => "text/plain") }
    result = client(api.origin).uploads.download("/999/notes")
    assert_equal "notes body", result.body.read
    assert_equal "text/plain", result.content_type
    assert_equal 10, result.content_length
    assert_equal "notes", result.filename
    result.body.close
  end

  def test_unknown_type_and_length_are_nil
    api = listen do |s, _, _|
      s.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nstreamed")
    end
    client(api.origin).uploads.download("/") do |file|
      assert_nil file.content_type
      assert_nil file.content_length
      assert_equal "download", file.filename
      assert_equal "streamed", file.body.read
    end
  end

  def test_a_content_encoded_answer_is_decoded_and_has_no_length
    zipped = StringIO.new.tap { |io| Zlib::GzipWriter.wrap(io) { |gz| gz.write("x" * 1000) } }.string
    storage = listen { |s, _, _| respond(s, 200, zipped, "Content-Encoding" => "gzip") }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    client(api.origin).uploads.download("/f/x") do |file|
      assert_nil file.content_length, "a gzip Content-Length counts other bytes than the body reads"
      assert_equal "x" * 1000, file.body.read
    end
  end

  def test_a_redirect_to_sign_in_is_an_auth_error
    [ "/session/new", "/session/menu", "/session" ].each do |location|
      api = listen { |s, _, _| redirect(s, location) }
      error = assert_raises(Fizzy::AuthError) { client(api.origin).uploads.download("/999/f/a.pdf") }
      assert_equal "auth_required", error.code
      assert_equal 302, error.http_status
      assert_match(/sign in/, error.hint)
      assert_equal 1, api.seen.size
    end
  end

  def test_a_session_path_off_origin_is_not_sign_in
    storage = listen { |s, _, _| respond(s, 200, "ok") }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}/session/new") }
    client(api.origin).uploads.download("/f/a") { |file| assert_equal "ok", file.body.read }
  end

  def test_a_same_origin_disk_redirect_carries_no_credentials
    api = listen do |s, target, _|
      target.start_with?("/rails/") ? respond(s, 200, PDF) : redirect(s, SIGNED)
    end
    client(api.origin, auth: Fizzy::CookieAuth.new("session-secret")).uploads.download("/999/f/report.pdf") do |file|
      assert_equal PDF, file.body.read
    end

    hop1, hop2 = api.seen
    assert_equal "session_token=session-secret", hop1.headers["cookie"]
    assert_equal SIGNED, hop2.target
    assert_nil hop2.headers["cookie"]
    assert_nil hop2.headers["authorization"]
  end

  def test_refuses_an_unsafe_location
    {
      nil => "has no Location",
      "http://storage.example/k?sig=SECRET123" => "does not name an https URL",
      "https://user:SECRET123@storage.example/k" => "names a Location carrying a username or password",
      "ftp://storage.example/k?sig=SECRET123" => "does not name an https URL",
      "https://%zz/SECRET123" => "names a Location that does not parse"
    }.each do |location, why|
      api = listen { |s, _, _| location ? redirect(s, location) : respond(s, 302) }
      error = assert_raises(Fizzy::APIError, location.inspect) { client(api.origin).uploads.download("/f/a") }
      assert_equal "The download's redirect (HTTP 302) #{why}; not followed", error.message
      assert_equal 302, error.http_status
      refute_match(/SECRET123|storage\.example/, "#{error.message} #{error.hint}")
      assert_equal 1, api.seen.size, "#{location.inspect} is not resent"
    end
  end

  def test_hop1_is_resent_on_503_and_429_honouring_retry_after
    storage = listen { |s, _, _| respond(s, 200, PDF) }
    api = listen do |s, _, n|
      case n
      when 1 then respond(s, 503, "", "Retry-After" => "0")
      when 2 then respond(s, 429)
      else redirect(s, "#{storage.origin}#{SIGNED}")
      end
    end
    hooks = Recorder.new
    client(api.origin, hooks: hooks).uploads.download("/f/a.pdf") { |file| assert_equal PDF, file.body.read }
    assert_equal 3, api.seen.size
    assert_equal 2, hooks.retries.size
    assert(hooks.retries.all? { |url, *| url == api.origin })
  end

  def test_hop1_never_resends_a_500
    api = listen { |s, _, _| respond(s, 500, "{}") }
    error = assert_raises(Fizzy::APIError) { client(api.origin).uploads.download("/f/a.pdf") }
    assert_equal 500, error.http_status
    refute error.retryable?
    assert_equal 1, api.seen.size
  end

  def test_hop1_under_one_attempt_is_sent_once
    api = listen { |s, _, _| respond(s, 503) }
    error = assert_raises(Fizzy::APIError) { client(api.origin, max_retries: 1).uploads.download("/f/a.pdf") }
    assert_equal 503, error.http_status
    assert error.retryable?
    assert_equal 1, api.seen.size
  end

  def test_hop1_errors_render_no_path
    api = listen { |s, _, _| respond(s, 404, "{}") }
    error = assert_raises(Fizzy::NotFoundError) do
      client(api.origin).uploads.download("/999/secret-path/a.pdf?token=SECRET123")
    end
    refute_match(/secret-path|SECRET123/, "#{error.message} #{error.hint}")
  end

  def test_hop2_is_never_resent_and_follows_no_redirect
    foreign = listen { |s, _, _| respond(s, 200, "foreign") }
    { 503 => "download failed with status 503", 403 => "download failed with status 403",
      302 => "redirect 302 on the signed download hop is not followed" }.each do |status, message|
      storage = listen do |s, _, _|
        status == 302 ? redirect(s, "#{foreign.origin}/x") : respond(s, status, "SECRET123 body")
      end
      api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
      error = assert_raises(Fizzy::APIError) { client(api.origin).uploads.download("/f/a.pdf") }
      assert_equal message, error.message
      assert_equal status, error.http_status
      refute_match(/SECRET123/, "#{error.message} #{error.hint}")
      assert_nil error.cause
      assert_equal 1, storage.seen.size, "hop 2 is never resent on #{status}"
      assert_equal 1, api.seen.size
    end
    assert_empty foreign.seen
  end

  def test_under_an_app_executor_hop1_is_one_execute
    storage = listen { |s, _, _| respond(s, 200, PDF) }
    executor = ScriptedExecutor.new(Fizzy::ExecutorResponse.new(status: 302,
      headers: { "Location" => "#{storage.origin}#{SIGNED}" }, body: ""))
    hooks = Recorder.new
    client("https://fizzy.example", executor: executor, hooks: hooks).uploads.download("/999/f/a.pdf") do |file|
      assert_equal PDF, file.body.read
    end

    request = sole(executor.requests)
    assert_equal "UploadsDownload", request.operation_id
    assert_equal "GET", request.method
    assert_equal "https://fizzy.example/999/f/a.pdf", request.url
    assert_equal [ "User-Agent" ], request.headers.keys
    assert request.idempotent?
    assert_equal [ 429, 502, 503, 504 ], request.retry_policy.retry_on
    refute_includes request.retry_policy.retry_on, 500
    assert_nil sole(storage.seen).headers["authorization"]
    assert_equal [ "GET https://fizzy.example" ], hooks.starts
  end

  def test_an_executor_that_followed_the_redirect_answers_the_file
    executor = ScriptedExecutor.new(Fizzy::ExecutorResponse.new(status: 200,
      headers: { "Content-Type" => "application/pdf", "Content-Length" => "9" }, body: PDF))
    client("https://fizzy.example", executor: executor).uploads.download("/999/f/a.pdf") do |file|
      assert_equal PDF, file.body.read
      assert_equal 9, file.content_length
    end
  end

  def test_an_executor_status_error_is_not_resent
    executor = ScriptedExecutor.new(Fizzy::ExecutorResponse.new(status: 503, body: ""))
    error = assert_raises(Fizzy::APIError) do
      client("https://fizzy.example", executor: executor).uploads.download("/999/f/a.pdf")
    end
    assert_equal 503, error.http_status
    assert_equal 1, executor.requests.size
  end

  def test_under_the_default_executor
    api, storage = two_hops
    config = Fizzy::Config.new(base_url: api.origin, base_delay: 0.0, max_jitter: 0.0)
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("secret-token"))
    client(api.origin, executor: default).uploads.download("/f/a.pdf") { |file| assert_equal PDF, file.body.read }
    hop1 = sole(api.seen)
    assert_equal "Bearer secret-token", hop1.headers["authorization"]
    assert_nil hop1.headers["accept"]
    assert_nil sole(storage.seen).headers["authorization"]

    bad = listen { |s, _, _| redirect(s, "https://%zz/x") }
    config = Fizzy::Config.new(base_url: bad.origin, base_delay: 0.0, max_jitter: 0.0)
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    error = assert_raises(Fizzy::APIError) { client(bad.origin, executor: default).uploads.download("/f/a") }
    assert_equal 302, error.http_status
    assert_equal 1, bad.seen.size, "an unparsable Location is not resent"
  end

  def test_a_request_a_wrapper_rebuilt_is_still_a_download
    api = listen { |s, target, _| target.start_with?("/f/") ? redirect(s, SIGNED) : respond(s, 200, PDF) }
    config = Fizzy::Config.new(base_url: api.origin, base_delay: 0.0, max_jitter: 0.0)
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("secret-token"))
    rebuilding = Object.new
    rebuilding.define_singleton_method(:call) do |request|
      default.call(Fizzy::ExecutorRequest.new(method: request.method, url: request.url, operation: request.operation,
        operation_id: request.operation_id, headers: request.headers.merge("X-Trace" => "1"), idempotent: true))
    end
    client(api.origin, executor: rebuilding).uploads.download("/f/a.pdf") { |file| assert_equal PDF, file.body.read }
    hop1, hop2 = api.seen
    assert_equal "Bearer secret-token", hop1.headers["authorization"]
    assert_equal "1", hop1.headers["x-trace"]
    assert_nil hop2.headers["authorization"]
    assert_nil hop2.headers["x-trace"]
  end

  def test_hop1_timeout_is_resent_then_a_network_error
    api = listen { |_, _, _| sleep }
    hooks = Recorder.new
    error = assert_raises(Fizzy::NetworkError) do
      client(api.origin, max_retries: 2, timeout: 0.2, hooks: hooks).uploads.download("/999/secret-path/a.pdf")
    end
    assert error.retryable?
    assert_equal 2, api.seen.size
    assert_equal 1, hooks.retries.size
    refute_match(/secret-path/, "#{error.message} #{error.hint}")
    assert_nil error.cause
  end

  def test_a_dial_failure_is_resent_and_renders_no_url
    port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
    hooks = Recorder.new
    error = assert_raises(Fizzy::NetworkError) do
      client("http://127.0.0.1:#{port}", max_retries: 2, hooks: hooks).uploads.download("/999/secret-path/a.pdf")
    end
    assert error.retryable?
    assert_equal 1, hooks.retries.size
    rendered = "#{error.message} #{error.hint} #{hooks.starts.join} #{hooks.retries.map { |r| r[2].message }.join}"
    refute_match(/secret-path/, rendered)
  end

  def test_hop2_stalls_are_bounded_only_while_the_caller_reads
    stall = 0.3
    storage = listen do |s, _, _|
      s.write("HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\npartial")
      sleep
    end
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    result = client(api.origin, stall: stall).uploads.download("/f/a.pdf")
    sleep(stall * 3)
    assert_equal "partial", result.body.read(7), "time between reads isn't counted"

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(Fizzy::NetworkError) { result.body.read }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert error.retryable?
    assert_equal "The download from #{storage.origin} timed out while reading the file from the storage service",
      error.message
    assert_operator elapsed, :<, stall * 20
    result.body.close
  end

  def test_a_silent_storage_service_is_a_stall_before_the_answer
    storage = listen { |_, _, _| sleep }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    error = assert_raises(Fizzy::NetworkError) { client(api.origin, stall: 0.3).uploads.download("/f/a.pdf") }
    assert error.retryable?
    assert_equal "The download from #{storage.origin} timed out while waiting for the storage service to answer",
      error.message
    assert_equal 1, storage.seen.size
  end

  def test_closing_mid_body_ends_the_connection
    ended = Queue.new
    storage = listen do |s, _, _|
      s.write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n")
      s.write("x" * 10)
      ended << (s.read(1).nil? ? :eof : :data) # the client sends nothing more, so this waits for its close
    end
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    result = client(api.origin).uploads.download("/f/a.pdf")
    assert_equal "x" * 10, result.body.readpartial(100)
    result.body.close
    assert result.body.closed?
    assert_raises(IOError) { result.body.read }
    assert_equal :eof, Timeout.timeout(5) { ended.pop }
  end

  def test_the_block_form_closes_the_body
    api, = two_hops
    kept = nil
    returned = client(api.origin).uploads.download("/f/a.pdf") { |file| (kept = file) && :done }
    assert_equal :done, returned
    assert kept.body.closed?
  end

  def test_the_body_reads_as_an_io
    api, = two_hops
    client(api.origin).uploads.download("/f/a.pdf") do |file|
      assert_equal Encoding::BINARY, file.body.read(4).encoding
      out = StringIO.new(+"%PDF".b)
      out.seek(4)
      IO.copy_stream(file.body, out)
      assert_equal PDF, out.string
      assert file.body.eof?
      assert_nil file.body.read(1)
      assert_equal "", file.body.read
    end
  end

  # A provider whose first token is refused and whose refresh is accepted.
  class RefreshingProvider
    include Fizzy::TokenProvider

    attr_reader :refreshes

    def initialize
      @token = "stale"
      @refreshes = 0
    end

    def access_token = @token
    def refreshable? = true

    def refresh
      @refreshes += 1
      @token = "fresh"
      true
    end
  end

  def test_a_401_that_refreshed_the_token_is_sent_again_once
    storage = listen { |s, _, _| respond(s, 200, PDF) }
    api = listen do |s, _, n|
      n == 1 ? respond(s, 401, "{}") : redirect(s, "#{storage.origin}#{SIGNED}")
    end
    provider = RefreshingProvider.new
    config = Fizzy::Config.new(base_url: api.origin, max_retries: 1, base_delay: 0.0, max_jitter: 0.0)
    Fizzy::Client.new(config: config, token_provider: provider).uploads.download("/f/a.pdf") do |file|
      assert_equal PDF, file.body.read
    end
    assert_equal 1, provider.refreshes
    assert_equal [ "Bearer stale", "Bearer fresh" ], api.seen.map { |s| s.headers["authorization"] }
    assert_nil sole(storage.seen).headers["authorization"]
  end

  def test_a_401_after_the_refresh_is_an_auth_error
    api = listen { |s, _, _| respond(s, 401, "{}") }
    config = Fizzy::Config.new(base_url: api.origin, max_retries: 3, base_delay: 0.0, max_jitter: 0.0)
    provider = RefreshingProvider.new
    assert_raises(Fizzy::AuthError) do
      Fizzy::Client.new(config: config, token_provider: provider).uploads.download("/f/a.pdf")
    end
    assert_equal 2, api.seen.size, "sent again once, never more"
    assert_equal 1, provider.refreshes
  end

  def test_a_read_cut_short_leaves_the_body_readable
    release = Queue.new
    storage = listen do |s, _, _|
      s.write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nab")
      release.pop
      s.write("cd")
    end
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    client(api.origin).uploads.download("/f/a.pdf") do |file|
      assert_equal "ab", file.body.read(2)
      assert_raises(Timeout::Error) { Timeout.timeout(0.2) { file.body.read(1) } }
      release << true
      assert_equal "cd", file.body.read, "the cut read's chunk is the next read's"
    end
  end

  def test_readpartial_takes_zero_and_refuses_a_negative_length
    api = listen { |s, _, _| respond(s, 200, PDF) }
    client(api.origin).uploads.download("/999/f/a.pdf") do |file|
      assert_equal "".b, file.body.readpartial(0)
      assert_raises(ArgumentError) { file.body.readpartial(-1) }
      assert_equal PDF, file.body.read, "neither consumed a byte"
    end
  end

  def test_a_body_cut_short_of_its_length_is_a_network_error
    storage = listen { |s, _, _| s.write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nab") }
    api = listen { |s, _, _| redirect(s, "#{storage.origin}#{SIGNED}") }
    client(api.origin).uploads.download("/f/a.pdf") do |file|
      assert_raises(Fizzy::NetworkError) { file.body.read }
    end
  end

  # Faraday's :test adapter streams nothing: the whole answer arrives at once.
  def test_through_adapters_that_do_not_stream
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.get("/f/a.pdf") { [ 302, { "Location" => "https://storage.example#{SIGNED}" }, "" ] }
      stub.get("/f/gone") { [ 404, { "Content-Type" => "application/json" }, "{}" ] }
      stub.get("/f/direct") { [ 200, { "Content-Type" => "text/plain" }, "direct" ] }
    end
    storage = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.get(SIGNED) do |env|
        assert_nil env.request_headers["Authorization"]
        [ 200, { "Content-Type" => "application/pdf", "Content-Length" => "9" }, PDF ]
      end
      stub.get("/redirecting") { [ 302, { "Location" => "https://elsewhere.example/" }, "" ] }
    end
    config = Fizzy::Config.new(base_url: "https://fizzy.example", max_retries: 1)
    downloads = Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"),
      faraday: ->(f) { f.adapter :test, stubs }, storage_faraday: ->(f) { f.adapter :test, storage }).uploads

    downloads.download("/f/a.pdf") do |file|
      assert_equal PDF, file.body.read
      assert_equal 9, file.content_length
      assert_equal "application/pdf", file.content_type
    end
    downloads.download("/f/direct") { |file| assert_equal "direct", file.body.read }
    assert_raises(Fizzy::NotFoundError) { downloads.download("/f/gone") }

    stubs.get("/f/bounce") { [ 302, { "Location" => "https://storage.example/redirecting" }, "" ] }
    error = assert_raises(Fizzy::APIError) { downloads.download("/f/bounce") }
    assert_equal "redirect 302 on the signed download hop is not followed", error.message
  end

  def test_filename
    downloads = client("https://fizzy.example").uploads
    {
      "https://fizzy.example/a/b/report.pdf" => "report.pdf",
      "https://fizzy.example/a/q3%20report.pdf?x=1" => "q3 report.pdf",
      "https://fizzy.example/a/%E2%9C%93.txt" => "✓.txt",
      "https://fizzy.example/a/b/" => "b",
      "https://fizzy.example/" => "download",
      "https://fizzy.example/a/.." => "download",
      "https://fizzy.example/a/..%2F..%2Fetc%2Fpasswd" => "download",
      "https://fizzy.example/a/%2e%2e" => "download",
      "https://fizzy.example/a/a%5Cb" => "download",
      "https://fizzy.example/1/rails/active_storage/blobs/redirect/s/a%20b.png?disposition=attachment" => "a b.png",
      "https://x/y/" => "y",
      "https://fizzy.example/1/export.zip" => "export.zip"
    }.each { |url, name| assert_equal name, downloads.send(:download_filename, url), url }
  end
end
