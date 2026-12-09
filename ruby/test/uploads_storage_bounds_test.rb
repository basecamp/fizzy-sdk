# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "socket"

# The storage hop's bounds (README "Uploads"): bounded wherever no bytes move,
# never as a whole. Real listeners on 127.0.0.1 and the transport the SDK
# builds by default (Faraday's Net::HTTP adapter, with the SDK's own
# extension and middleware); only the stall and TLS bounds are shortened,
# through the test seam Http#override_storage_timeouts.
class UploadsStorageBoundsTest < Minitest::Test
  DATA = "hello upload"
  PATH = "/rails/active_storage/disk/TOKEN123/logo.png?X-Amz-Signature=SECRETSIG"

  # A listener serving each connection on its own thread, so one held open
  # never blocks the next. The handler gets the socket after the request
  # line and headers were read, and owns the body and the answer; with
  # +raw:+, it gets the socket before anything is read, for a peer that
  # doesn't speak HTTP.
  class Listener
    Seen = Struct.new(:method, :target, :headers)

    attr_reader :seen

    # +rcvbuf+: each connection's receive buffer, fixed before listen so
    # Linux doesn't autotune it.
    def initialize(rcvbuf: nil, raw: false, &handler)
      @server = Socket.new(:INET, :STREAM)
      @server.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, rcvbuf) if rcvbuf
      @server.bind(Addrinfo.tcp("127.0.0.1", 0))
      @server.listen(16)
      @seen = Queue.new
      @threads = Queue.new
      @acceptor = Thread.new do
        loop do
          socket, = @server.accept
          @threads << Thread.new(socket) { |s| raw ? hold(s, handler) : serve(s, handler) }
        end
      rescue IOError, SystemCallError
        nil
      end
    end

    def port = @server.local_address.ip_port
    def origin = "http://127.0.0.1:#{port}"

    def stop
      @server.close
      @acceptor.join(1)
      until @threads.empty?
        thread = @threads.pop
        thread.kill
        thread.join(1)
      end
    end

    def methods_seen
      list = []
      list << @seen.pop until @seen.empty?
      list.each { |s| @seen << s }
      list.map(&:method)
    end

    private

    def hold(socket, handler)
      handler.call(socket)
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close unless socket.closed?
    end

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
        handler.call(socket, method, headers)
      end
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close unless socket.closed?
    end
  end

  def listen(rcvbuf: nil, raw: false, &handler)
    (@listeners ||= []) << Listener.new(rcvbuf: rcvbuf, raw: raw, &handler)
    @listeners.last
  end

  def teardown
    @listeners&.each(&:stop)
  end

  def answer(socket, status, body = "")
    socket.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
      "Connection: close\r\n\r\n#{body}")
  end

  # The create's answer: the blob the request named, to be PUT to +url+.
  def create(socket, headers, url)
    blob = JSON.parse(socket.read(headers["content-length"].to_i))["blob"]
    answer(socket, 200, JSON.generate(
      "id" => "blob-1", "key" => "k1", "filename" => blob["filename"], "content_type" => blob["content_type"],
      "byte_size" => blob["byte_size"], "checksum" => blob["checksum"],
      "direct_upload" => { "url" => url, "headers" => { "Content-Type" => "image/png", "Content-MD5" => blob["checksum"] } },
      "signed_id" => "signed-123", "attachable_sgid" => "sgid-456"))
  end

  # One listener as API and storage: POSTs are the create, PUTs go to +put+,
  # called with (socket, headers, attempt).
  def same_origin(rcvbuf: nil, &put)
    attempts = 0
    server = nil
    server = listen(rcvbuf: rcvbuf) do |socket, method, headers|
      if method == "POST"
        create(socket, headers, "#{server.origin}#{PATH}")
      else
        put.call(socket, headers, attempts += 1)
      end
    end
    server
  end

  def client(origin, stall: nil, tls: nil, max_retries: 1, timeout: 30, **options)
    config = Fizzy::Config.new(base_url: origin, max_retries: max_retries, base_delay: 0.0, max_jitter: 0.0,
      timeout: timeout)
    client = Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"), **options)
    client.http.send(:override_storage_timeouts, stall: stall, tls: tls) if stall || tls
    client
  end

  def hang = sleep

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [ result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
  end

  def assert_phase(error, phase, origin)
    assert_instance_of Fizzy::NetworkError, error
    assert error.retryable?, "a stall is retryable"
    assert_equal "The upload to #{origin} timed out while #{phase}", error.message
    assert_nil error.cause
    refute_includes error.inspect, "SECRETSIG"
    refute_includes error.inspect, "TOKEN123"
  end

  # -- the bounds ---------------------------------------------------------------

  def test_the_storage_connection_takes_its_bounds_from_the_constants_not_the_api_timeout
    options = client("https://fizzy.do", timeout: 7).http.instance_variable_get(:@storage).options

    assert_equal 30, options.open_timeout
    assert_equal 120, options.read_timeout
    assert_equal 120, options.write_timeout
    assert_nil options.timeout, "nothing caps the PUT as a whole"
    assert_equal [ 30, 10, 120 ], [ Fizzy::Http::STORAGE_CONNECT_TIMEOUT, Fizzy::Http::STORAGE_TLS_TIMEOUT,
                                    Fizzy::Http::STORAGE_STALL_TIMEOUT ]
  end

  # -- never answers --------------------------------------------------------------

  def test_a_put_the_storage_service_takes_and_never_answers_fails_as_a_retryable_network_error_naming_the_phase
    server = same_origin do |socket, headers, _|
      socket.read(headers["content-length"].to_i)
      hang
    end

    error, elapsed = timed do
      assert_raises(Fizzy::NetworkError) { client(server.origin, stall: 0.3).uploads.upload(DATA, account_id: "9", filename: "a") }
    end

    assert_phase error, "waiting for the storage service to answer", server.origin
    assert_operator elapsed, :<, 5
    assert_equal %w[POST PUT], server.methods_seen
  end

  def test_a_put_that_never_answers_is_resent_and_the_resend_can_succeed
    server = same_origin do |socket, headers, attempt|
      body = socket.read(headers["content-length"].to_i)
      attempt == 1 ? hang : answer(socket, body == DATA ? 204 : 400)
    end

    _, elapsed = timed do
      client(server.origin, stall: 0.3, max_retries: 2).uploads.upload(DATA, account_id: "9", filename: "a")
    end

    assert_equal %w[POST PUT PUT], server.methods_seen
    assert_operator elapsed, :<, 5
  end

  def test_a_put_whose_body_storage_never_takes_fails_while_sending_the_file
    data = "x" * (32 * 1024 * 1024)
    server = same_origin { |_socket, _headers, _| hang }

    error, elapsed = timed do
      assert_raises(Fizzy::NetworkError) { client(server.origin, stall: 0.3).uploads.upload(data, account_id: "9", filename: "a") }
    end

    assert_phase error, "sending the file", server.origin
    assert_operator elapsed, :<, 5
  end

  def test_a_tls_handshake_the_storage_host_never_answers_fails_within_the_tls_bound_while_connecting
    # The black hole holds the TCP connection and never speaks TLS. It reads
    # nothing: parsed as HTTP, the ClientHello's random bytes hold a bare
    # "\n" line about one handshake in fifty, which crashed the parser and
    # closed the socket, failing the handshake at once instead of at the
    # bound.
    storage = listen(raw: true) { |_socket| hang }
    api = listen { |socket, _method, headers| create(socket, headers, "https://127.0.0.1:#{storage.port}#{PATH}") }

    error, elapsed = timed do
      assert_raises(Fizzy::NetworkError) { client(api.origin, tls: 0.3).uploads.upload(DATA, account_id: "9", filename: "a") }
    end

    assert_phase error, "connecting to the storage service", "https://127.0.0.1:#{storage.port}"
    assert_operator elapsed, :<, 5, "the TLS bound, not the 30 s open_timeout or the 120 s stall"
  end

  def test_a_proxy_that_never_answers_connect_fails_while_connecting
    proxy = listen { |_socket, _method, _headers| hang }
    url = "https://storage.invalid/bucket/key?X-Amz-Signature=SECRETSIG"
    api = listen { |socket, _method, headers| create(socket, headers, url) }
    client = client(api.origin, stall: 0.3, storage_faraday: ->(f) { f.proxy = "http://127.0.0.1:#{proxy.port}" })

    error, elapsed = timed do
      assert_raises(Fizzy::NetworkError) { client.uploads.upload(DATA, account_id: "9", filename: "a") }
    end

    assert_phase error, "connecting to the storage service", "https://storage.invalid"
    assert_operator elapsed, :<, 5
    seen = proxy.seen.pop(timeout: 1)
    assert_equal [ "CONNECT", "storage.invalid:443" ], [ seen&.method, seen&.target ], "the proxy saw the CONNECT"
  end

  # -- progress is not a stall --------------------------------------------------------

  def test_an_answer_whose_body_stalls_after_its_status_keeps_the_status
    server = same_origin do |socket, headers, _|
      socket.read(headers["content-length"].to_i)
      socket.write("HTTP/1.1 201 Created\r\nContent-Length: 100\r\n\r\npartial")
      hang
    end

    _, elapsed = timed { client(server.origin, stall: 0.3).uploads.upload(DATA, account_id: "9", filename: "a") }

    assert_equal %w[POST PUT], server.methods_seen
    assert_operator elapsed, :>=, 0.3, "the body was read until it stalled"
  end

  # The test above holds for the adapter the bundle resolved; the gemspec
  # holds an app's to the same: faraday-net_http 2.x saved the status only
  # after the body, so a stalled 201 would have been resent.
  def test_the_gemspec_admits_only_an_adapter_that_saves_the_status_before_the_body
    spec = Gem::Specification.load(File.expand_path("../fizzy-sdk.gemspec", __dir__))
    adapter = spec.runtime_dependencies.find { |dependency| dependency.name == "faraday-net_http" }

    refute_nil adapter, "fizzy-sdk declares faraday-net_http"
    refute adapter.match?("faraday-net_http", "2.1.0"), "2.x saves the status after the body"
    assert adapter.match?("faraday-net_http", "3.0.0")
  end

  # What separates the stall bound from a cap on the whole send (Go's
  # TestUploadSlowButProgressingStorageSucceeds): storage reads the body in
  # bursts with a pause after each, shorter than the bound, so the PUT takes
  # several bounds in all. Storage's receive buffer is fixed small, so what is
  # in flight once the last byte is written is about the sender's buffer (4
  # MiB at most on Linux and macOS), under one burst: the wait for the answer
  # stays under the bound too.
  def test_a_slow_but_progressing_send_longer_than_the_stall_bound_succeeds
    burst = 8 * 1024 * 1024
    data = "y" * (6 * burst)
    server = same_origin(rcvbuf: 64 * 1024) do |socket, headers, _|
      left = headers["content-length"].to_i
      while left.positive?
        slice = [ left, burst ].min
        left -= slice
        slice -= socket.readpartial([ slice, 64 * 1024 ].min).bytesize while slice.positive?
        sleep 0.15
      end
      answer(socket, 204)
    end

    _, elapsed = timed { client(server.origin, stall: 0.3).uploads.upload(data, account_id: "9", filename: "a") }

    assert_operator elapsed, :>, 0.9, "the send outlasted the stall bound three times over"
    assert_equal %w[POST PUT], server.methods_seen
  end

  def test_an_answer_body_that_dribbles_inside_the_bound_is_read_whole
    server = same_origin do |socket, headers, _|
      socket.read(headers["content-length"].to_i)
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n")
      8.times do
        sleep 0.1
        socket.write("x")
      end
    end

    _, elapsed = timed { client(server.origin, stall: 0.4).uploads.upload(DATA, account_id: "9", filename: "a") }

    assert_operator elapsed, :>=, 0.8, "every byte was waited for, none cut short"
  end

  # Time reading the caller's source is not storage's: a source that takes
  # longer than the bound for each chunk still uploads.
  class SlowSource
    def initialize(chunks, size) = (@left = chunks) && (@size = size)

    def read(length = nil, outbuf = nil)
      if @left.zero?
        length.nil? ? +"" : nil
      else
        @left -= 1
        sleep 0.45
        chunk = "z" * [ length || @size, @size ].min
        outbuf ? outbuf.replace(chunk) : chunk
      end
    end

    def close = nil
  end

  def test_a_source_slower_than_the_stall_bound_still_uploads
    server = same_origin do |socket, headers, _|
      socket.read(headers["content-length"].to_i)
      answer(socket, 204)
    end
    body = Fizzy::RequestBody.stream(length: 3 * 1024) { SlowSource.new(3, 1024) }

    _, elapsed = timed { client(server.origin, stall: 0.3).uploads.upload(body, account_id: "9", filename: "a") }

    assert_operator elapsed, :>, 2.5, "two readings of the source, each chunk slower than the bound"
    assert_equal %w[POST PUT], server.methods_seen
  end

  # Config#timeout is the API's, never the PUT's: with it at 1 s, a PUT that
  # storage takes in slices over about 3 s, and answers well after the last
  # byte, succeeds.
  def test_the_api_timeout_does_not_bound_the_put
    server = same_origin do |socket, headers, _|
      left = headers["content-length"].to_i
      left -= socket.readpartial(4096).bytesize
      sleep 1.3
      socket.read(left)
      sleep 1.3
      answer(socket, 204)
    end

    _, elapsed = timed do
      client(server.origin, timeout: 1).uploads.upload("w" * (8 * 1024 * 1024), account_id: "9", filename: "a")
    end

    assert_operator elapsed, :>, 2.5
    assert_equal %w[POST PUT], server.methods_seen
  end
end
