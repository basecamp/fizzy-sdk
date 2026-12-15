# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# The response size caps (Security::MAX_RESPONSE_BODY_BYTES for a success,
# Security::MAX_ERROR_BODY_BYTES for an error) are held while the body is
# read: a declared Content-Length past the success cap is refused before any
# of it is read, and a body that runs past either cap stops being read there.
# Real listeners on 127.0.0.1 that count the bytes they managed to write, so
# a read that went on past the cap shows.
class ResponseSizeCapTest < Minitest::Test
  SUCCESS_CAP = Fizzy::Security::MAX_RESPONSE_BODY_BYTES
  ERROR_CAP = Fizzy::Security::MAX_ERROR_BODY_BYTES
  CHUNK = ("a" * 65_536).freeze
  # What the kernel's socket buffers can take after the client stops reading:
  # a write count past the cap by more than this means the client read on.
  SLACK = 16 * 1024 * 1024

  # Answers every request with +status+ and +extra+ headers, then the body
  # +body+ describes: [:chunked, n] streams n bytes chunked (it stops early when
  # the client hangs up), [:declared, n] declares a Content-Length of n and
  # sends nothing, holding the connection open until the client closes it,
  # and [:stalled, n] streams n bytes chunked (a multiple of CHUNK) and then
  # sends nothing more, the chunked body never ended, until the client closes.
  class Listener
    attr_reader :requests

    def initialize(status, body, extra = {})
      @server = TCPServer.new("127.0.0.1", 0)
      @requests = 0
      @written = Queue.new
      @thread = Thread.new do
        loop do
          socket = @server.accept
          @requests += 1
          while (line = socket.gets) && line != "\r\n"; end
          @written << serve(socket, status, body, extra)
        ensure
          socket&.close
        end
      rescue IOError, Errno::EBADF
        nil
      end
    end

    def origin = "http://127.0.0.1:#{@server.addr[1]}"

    # The body bytes written for the next request answered.
    def written = @written.pop(timeout: 30)

    def stop
      @server.close
      @thread.join(1)
    end

    private

    def serve(socket, status, (kind, size), extra)
      head = "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nConnection: close\r\n"
      head += extra.map { |k, v| "#{k}: #{v}\r\n" }.join
      if kind == :declared
        socket.write("#{head}Content-Length: #{size}\r\n\r\n")
        socket.read(1) # until the client closes
        0
      elsif kind == :stalled
        # n bytes chunked, then nothing: the connection held open, unended.
        socket.write("#{head}Transfer-Encoding: chunked\r\n\r\n")
        (size / CHUNK.bytesize).times { socket.write("#{CHUNK.bytesize.to_s(16)}\r\n#{CHUNK}\r\n") }
        socket.read(1) # until the client closes
        size
      else
        socket.write("#{head}Transfer-Encoding: chunked\r\n\r\n")
        written = 0
        while written < size
          piece = [ CHUNK.bytesize, size - written ].min
          socket.write("#{piece.to_s(16)}\r\n#{piece == CHUNK.bytesize ? CHUNK : CHUNK.byteslice(0, piece)}\r\n")
          written += piece
        end
        socket.write("0\r\n\r\n")
        written
      end
    rescue IOError, SystemCallError
      written.to_i
    end
  end

  def listen(status, body, extra = {})
    (@listeners ||= []) << Listener.new(status, body, extra)
    @listeners.last
  end

  def teardown
    @listeners&.each(&:stop)
  end

  def client(listener, **options)
    config = Fizzy::Config.new(base_url: listener.origin, max_retries: 3, base_delay: 0.0, max_jitter: 0.0,
      timeout: 5)
    Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"), **options)
  end

  def timed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [ result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - start ]
  end

  # -- a success body --------------------------------------------------------

  def test_a_declared_length_past_the_cap_is_refused_before_reading
    listener = listen(200, [ :declared, SUCCESS_CAP + 1 ])
    error, elapsed = timed { assert_raises(Fizzy::APIError) { client(listener).http.get("/1/boards.json") } }

    assert_match(/too large/i, error.message)
    assert_equal "api_error", error.code
    refute error.retryable?
    assert_equal 1, listener.requests
    # Not the read timeout (5 s): nothing of the body was waited for.
    assert_operator elapsed, :<, 3
  end

  def test_a_streamed_body_past_the_cap_stops_being_read_and_is_not_resent
    listener = listen(200, [ :chunked, SUCCESS_CAP * 4 ])
    error = assert_raises(Fizzy::APIError) { client(listener).http.get("/1/boards.json") }

    assert_match(/too large/i, error.message)
    assert_operator listener.written, :<, SUCCESS_CAP + SLACK
    assert_equal 1, listener.requests
  end

  def test_a_body_exactly_at_the_cap_reads_whole
    listener = listen(200, [ :chunked, SUCCESS_CAP ])
    response = client(listener).http.get("/1/boards.json")

    assert_equal SUCCESS_CAP, response.body.bytesize
  end

  def test_a_page_past_the_cap_stops_being_read
    listener = listen(200, [ :chunked, SUCCESS_CAP * 4 ])
    error = assert_raises(Fizzy::APIError) { client(listener).boards.list(account_id: "1").to_a }

    assert_match(/too large/i, error.message)
    assert_operator listener.written, :<, SUCCESS_CAP + SLACK
  end

  def test_the_default_executor_stops_reading_past_the_cap
    listener = listen(200, [ :chunked, SUCCESS_CAP * 4 ])
    config = Fizzy::Config.new(base_url: listener.origin, max_retries: 3, base_delay: 0.0, max_jitter: 0.0)
    executor = Fizzy::DefaultExecutor.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{listener.origin}/1/boards.json", idempotent: true)
    error = assert_raises(Fizzy::APIError) { executor.call(request) }

    assert_match(/too large/i, error.message)
    assert_operator listener.written, :<, SUCCESS_CAP + SLACK
    assert_equal 1, listener.requests
  end

  # An adapter the app installs reads the body whole; the check after the
  # read still refuses it.
  def test_under_an_apps_own_adapter_the_check_after_the_read_stands
    listener = listen(200, [ :chunked, SUCCESS_CAP + 1 ])
    client = client(listener, faraday: ->(f) { f.adapter :net_http })
    error = assert_raises(Fizzy::APIError) { client.boards.list(account_id: "1").to_a }

    assert_match(/too large/i, error.message)
    assert_equal SUCCESS_CAP + 1, listener.written
  end

  # -- an error body ---------------------------------------------------------

  # A body read whole (another adapter, an app executor) is cut to the same
  # prefix the SDK's own read keeps.
  def test_an_error_body_read_whole_is_cut_to_the_same_prefix
    big = "x" * (ERROR_CAP + 10)

    assert_equal ERROR_CAP, Fizzy.validation_error(big).body.bytesize
    assert_kind_of Fizzy::NotFoundError, Fizzy.error_from_response(404, big)
    assert_equal "Request failed (HTTP 418)", Fizzy::Http.allocate.send(:map_status, 418, big, {}).message
  end

  def test_an_error_body_past_its_cap_is_read_to_the_cap_and_keeps_its_status
    listener = listen(422, [ :chunked, 64 * 1024 * 1024 ])
    error = assert_raises(Fizzy::ValidationError) { client(listener).http.get("/1/boards.json") }

    assert_equal 422, error.http_status
    assert_equal ERROR_CAP, error.body.bytesize
    assert_operator listener.written, :<, ERROR_CAP + SLACK
  end

  def test_a_server_error_with_a_body_past_its_cap_keeps_its_mapping
    listener = listen(404, [ :chunked, 64 * 1024 * 1024 ])
    error = assert_raises(Fizzy::NotFoundError) { client(listener).http.get("/1/boards.json") }

    assert_equal 404, error.http_status
    assert_operator listener.written, :<, ERROR_CAP + SLACK
  end

  def test_a_write_answered_500_with_a_body_past_its_cap_keeps_its_mapping
    listener = listen(500, [ :chunked, 64 * 1024 * 1024 ])
    error = assert_raises(Fizzy::APIError) { client(listener).http.post("/1/boards.json", body: {}) }

    assert_equal 500, error.http_status
    assert_operator listener.written, :<, ERROR_CAP + SLACK
  end

  # An error body that fills its cap exactly and then stalls ends at the cap:
  # its status maps, rather than the read waiting out the timeout (5 s) for a
  # byte past the cap.
  def test_an_error_body_that_fills_its_cap_and_stalls_ends_at_the_cap
    listener = listen(422, [ :stalled, ERROR_CAP ])
    error, elapsed = timed { assert_raises(Fizzy::ValidationError) { client(listener).http.get("/1/boards.json") } }

    assert_equal 422, error.http_status
    assert_equal ERROR_CAP, error.body.bytesize
    assert_operator elapsed, :<, 3
  end

  # -- a bodyless answer -----------------------------------------------------

  # A HEAD's Content-Length describes the GET's body, not one coming: it is
  # not refused, however large.
  def test_a_head_answer_declaring_a_length_past_the_cap_is_not_refused
    listener = listen(200, [ :declared, SUCCESS_CAP * 4 ])
    config = Fizzy::Config.new(base_url: listener.origin, max_retries: 3, base_delay: 0.0, max_jitter: 0.0, timeout: 5)
    executor = Fizzy::DefaultExecutor.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    request = Fizzy::ExecutorRequest.new(method: "HEAD", url: "#{listener.origin}/1/boards.json", idempotent: true)
    response = executor.call(request)

    assert_equal 200, response.status
  end

  # -- the storage answer ----------------------------------------------------

  # The storage PUT's answer body is never used: past the error cap it stops
  # being read, and the status stands.
  def test_a_storage_answer_body_stops_being_read_at_the_error_cap
    storage = listen(200, [ :chunked, 64 * 1024 * 1024 ])
    http = client(storage).http
    http.put_direct_upload("#{storage.origin}/put", headers: {}, body: Fizzy::RequestBody.bytes("hi"), length: 2)

    assert_operator storage.written, :<, ERROR_CAP + SLACK
    assert_equal 1, storage.requests
  end
end
