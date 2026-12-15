# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "logger"
require "pathname"
require "socket"
require "stringio"
require "tempfile"

# The one-call upload (Fizzy::Services::UploadsExtensions#upload): hash, create,
# check the answer, then the storage PUT to direct_upload.url with none of the
# API stack. Real listeners on 127.0.0.1, so what is asserted is what Net::HTTP
# put on the wire: its framing, its headers, whether it followed a redirect.
class UploadsUploadTest < Minitest::Test
  DATA = "hello upload"
  MD5 = "u5DT3gEmPtJ7lZyy7/An+Q=="
  SECRET = "X-Amz-Signature=SECRETSIG"

  # A listener that records each request (method, path, headers, body, and
  # whether it was chunked) and answers it with the block.
  class Listener
    Request = Struct.new(:method, :target, :headers, :body, :chunked, keyword_init: true) do
      def header(name) = headers.find { |k, _| k.casecmp?(name) }&.last
      def path = target.split("?").first
    end

    attr_reader :requests

    def initialize(&respond)
      @server = TCPServer.new("127.0.0.1", 0)
      @requests = []
      @mutex = Mutex.new
      @thread = Thread.new do
        loop do
          client = @server.accept
          begin
            request = read_request(client)
            @mutex.synchronize { @requests << request } if request
            client.write(respond.call(request)) if request
          rescue IOError, SystemCallError
            nil
          ensure
            client.close
          end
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

    def of(method) = @mutex.synchronize { @requests.select { |r| r.method == method } }

    # The one request of +method+; raises when there are none or several.
    def one(method)
      found = of(method)
      raise Minitest::Assertion, "expected one #{method}, got #{found.size}" unless found.size == 1

      found.first
    end

    private

    def read_request(client)
      line = client.gets
      if line
        method, target, = line.split(" ")
        headers = []
        while (header = client.gets) && header != "\r\n"
          name, value = header.chomp.split(":", 2)
          headers << [ name, value.to_s.strip ]
        end
        chunked = headers.any? { |k, v| k.casecmp?("transfer-encoding") && v.casecmp?("chunked") }
        length = headers.find { |k, _| k.casecmp?("content-length") }&.last
        body = chunked ? read_chunked(client) : client.read(length.to_i).to_s
        Request.new(method: method, target: target, headers: headers, body: body.b, chunked: chunked)
      end
    end

    def read_chunked(client)
      body = +""
      while (size = client.gets.to_s.strip.to_i(16)).positive?
        body << client.read(size)
        client.gets
      end
      client.gets
      body
    end
  end

  def listen(&respond)
    (@listeners ||= []) << Listener.new(&respond)
    @listeners.last
  end

  def teardown
    @listeners&.each(&:stop)
  end

  def json(status, body)
    text = JSON.generate(body)
    "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\nContent-Length: #{text.bytesize}\r\nConnection: close\r\n\r\n#{text}"
  end

  def status(code, headers = {})
    extra = headers.map { |k, v| "#{k}: #{v}\r\n" }.join
    "HTTP/1.1 #{code} X\r\n#{extra}Content-Length: 0\r\nConnection: close\r\n\r\n"
  end

  def answer(url, headers: nil, **over)
    {
      "id" => "blob-1", "key" => "k1", "filename" => "logo.png", "content_type" => "image/png", "byte_size" => 12,
      "checksum" => MD5,
      "direct_upload" => {
        "url" => url,
        "headers" => headers || { "Content-Type" => "image/png", "Content-MD5" => MD5,
                                  "Content-Disposition" => "inline; filename=\"logo.png\"",
                                  "x-amz-meta-custom_key" => "v1" }
      },
      "signed_id" => "signed-123", "attachable_sgid" => "sgid-456"
    }.merge(over.transform_keys(&:to_s))
  end

  # One listener as API and (same-origin) storage: the create answers +url+
  # (built from the origin), and each PUT answers the next of +puts+.
  def same_origin(path: "/rails/active_storage/disk/TOKEN/logo.png?#{SECRET}", puts: [ status(204) ], answer: nil)
    put_answers = puts.dup
    server = nil
    server = listen do |request|
      if request.method == "POST"
        json(200, answer || self.answer("#{server.origin}#{path}"))
      else
        put_answers.shift || status(500)
      end
    end
    server
  end

  def client(server, auth: nil, max_retries: 3, development_http_hosts: nil, **options)
    config = Fizzy::Config.new(base_url: server.origin, max_retries: max_retries, base_delay: 0.0, max_jitter: 0.0,
      development_http_hosts: development_http_hosts)
    if options.key?(:executor)
      Fizzy::Client.new(config: config, **options)
    elsif auth
      Fizzy::Client.new(config: config, auth_strategy: auth, **options)
    else
      Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("bearer-secret"), **options)
    end
  end

  # -- the happy path ---------------------------------------------------------

  def test_hashes_creates_then_puts_exactly_the_answered_headers_with_an_exact_length
    server = same_origin
    uploaded = client(server).uploads.upload(DATA, account_id: "999", filename: "logo.png")

    create = server.one("POST")
    assert_equal "/999/rails/active_storage/direct_uploads", create.path
    assert_equal({ "blob" => { "filename" => "logo.png", "byte_size" => 12, "content_type" => "image/png",
                               "checksum" => MD5 } }, JSON.parse(create.body))

    put = server.one("PUT")
    assert_equal "/rails/active_storage/disk/TOKEN/logo.png?#{SECRET}", put.target
    assert_equal DATA, put.body
    assert_equal "image/png", put.header("Content-Type")
    assert_equal MD5, put.header("Content-MD5")
    assert_equal "inline; filename=\"logo.png\"", put.header("Content-Disposition")
    assert_equal "v1", put.header("x-amz-meta-custom_key")
    assert_equal "12", put.header("Content-Length")
    assert_nil put.header("Transfer-Encoding")
    refute put.chunked
    assert_equal Fizzy::Http::USER_AGENT, put.header("User-Agent")

    assert_equal Fizzy::UploadedFile.new(signed_id: "signed-123", attachable_sgid: "sgid-456", filename: "logo.png",
      content_type: "image/png", byte_size: 12), uploaded
  end

  def test_the_uploaded_file_falls_back_to_what_was_sent
    server = nil
    server = listen do |request|
      request.method == "POST" ? json(200, answer("#{server.origin}/up").except("filename", "content_type", "byte_size")) : status(204)
    end
    uploaded = client(server).uploads.upload(DATA, account_id: "999", filename: "notes.md")

    assert_equal [ "notes.md", "text/markdown", 12 ], [ uploaded.filename, uploaded.content_type, uploaded.byte_size ]
  end

  def test_rich_text_tag_escapes_every_attribute_value
    file = Fizzy::UploadedFile.new(signed_id: "s", attachable_sgid: %(a"b&c<d>e'f), filename: "f", content_type: "t",
      byte_size: 1)

    assert_equal %(<action-text-attachment sgid="a&quot;b&amp;c&lt;d&gt;e&#39;f"></action-text-attachment>),
      file.rich_text_tag
    assert_equal %(<action-text-attachment sgid="a&quot;b&amp;c&lt;d&gt;e&#39;f" caption="&lt;b&gt; &amp; &quot;q&quot;"></action-text-attachment>),
      file.rich_text_tag(%(<b> & "q"))
  end

  def test_a_file_is_streamed_with_its_exact_length_and_its_name_and_type_by_default
    server = same_origin
    Tempfile.create([ "report", ".pdf" ]) do |f|
      f.binmode
      f.write("%PDF" * 50_000)
      f.flush
      progress = []
      uploaded = client(server).uploads.upload(Pathname.new(f.path), account_id: "999",
        on_progress: ->(sent, total) { progress << [ sent, total ] })

      blob = JSON.parse(server.one("POST").body)["blob"]
      assert_equal [ File.basename(f.path), "application/pdf", 200_000 ], blob.values_at("filename", "content_type", "byte_size")
      assert_equal Fizzy::ContentMD5.of("%PDF" * 50_000), blob["checksum"]
      put = server.one("PUT")
      assert_equal "200000", put.header("Content-Length")
      refute put.chunked
      assert_equal "%PDF" * 50_000, put.body
      assert_equal [ 200_000, 200_000 ], progress.last
      assert_equal progress.map(&:first).sort, progress.map(&:first)
      assert_equal 12, uploaded.byte_size # the create's answer wins
    end
  end

  def test_an_empty_file_uploads_with_a_zero_length
    server = same_origin
    progress = []
    client(server).uploads.upload("", account_id: "999", filename: "empty.txt",
      on_progress: ->(sent, total) { progress << [ sent, total ] })

    blob = JSON.parse(server.one("POST").body)["blob"]
    assert_equal [ 0, "1B2M2Y8AsgTpgAmY7PhCfg==" ], blob.values_at("byte_size", "checksum")
    put = server.one("PUT")
    assert_equal "0", put.header("Content-Length")
    assert_equal "", put.body
    assert_equal [ [ 0, 0 ] ], progress
  end

  def test_content_type_defaults_and_an_empty_one_is_unset
    server = same_origin(puts: [ status(204), status(204), status(204) ])
    uploads = client(server).uploads
    uploads.upload(DATA, account_id: "999", filename: "a.unknownext")
    uploads.upload(DATA, account_id: "999", filename: "a.JPG", content_type: "")
    uploads.upload(DATA, account_id: "999", filename: "a.png", content_type: "image/webp")

    assert_equal %w[application/octet-stream image/jpeg image/webp],
      server.of("POST").map { |r| JSON.parse(r.body).dig("blob", "content_type") }
  end

  def test_a_seekable_io_is_sent_from_where_it_stands
    server = same_origin
    io = StringIO.new("XYZ#{DATA}")
    io.read(3)
    client(server).uploads.upload(io, account_id: "999", filename: "logo.png")

    assert_equal MD5, JSON.parse(server.one("POST").body).dig("blob", "checksum")
    assert_equal DATA, server.one("PUT").body
  end

  # -- usage errors before any request ----------------------------------------

  def test_a_one_shot_stream_is_refused_before_any_request
    server = same_origin
    reader, writer = IO.pipe
    writer.write(DATA)
    writer.close

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(reader, account_id: "999", filename: "logo.png", byte_size: 12)
    end
    assert_includes error.message, "read only once"
    assert_empty server.requests
    assert_equal DATA, reader.read, "the pipe was not read"
  ensure
    reader&.close
  end

  def test_bytes_need_a_filename_and_a_size_must_agree
    server = same_origin
    uploads = client(server).uploads

    assert_raises(Fizzy::UsageError) { uploads.upload(DATA, account_id: "999") }
    assert_raises(Fizzy::UsageError) { uploads.upload(DATA, account_id: "999", filename: "") }
    assert_raises(Fizzy::UsageError) { uploads.upload(DATA, account_id: "999", filename: "a", byte_size: 11) }
    stream = Fizzy::RequestBody.stream(length: 13) { StringIO.new(DATA) }
    assert_raises(Fizzy::UsageError) { uploads.upload(stream, account_id: "999", filename: "a") }
    unsized = Fizzy::RequestBody.stream { StringIO.new(DATA) }
    error = assert_raises(Fizzy::UsageError) { uploads.upload(unsized, account_id: "999", filename: "a") }
    assert_includes error.message, "byte_size"
    assert_raises(Fizzy::UsageError) { uploads.upload(Object.new, account_id: "999", filename: "a") }
    assert_raises(Fizzy::UsageError) { uploads.upload(DATA, account_id: "999", filename: "a", on_progress: 1) }
    assert_empty server.requests
  end

  # -- the create's answer ------------------------------------------------------

  def test_an_answer_missing_what_the_put_needs_is_an_api_error_before_any_put
    [
      ->(origin) { answer("#{origin}/up", signed_id: "") },
      ->(origin) { answer("#{origin}/up").except("attachable_sgid") },
      ->(origin) { answer("#{origin}/up").merge("direct_upload" => { "url" => "", "headers" => {} }) },
      ->(origin) { answer("#{origin}/up").merge("direct_upload" => nil) },
      ->(origin) { answer("#{origin}/up", headers: { "X-Evil" => "a\r\nAuthorization: Bearer x" }) },
      ->(_) { [ 1, 2 ] }
    ].each do |build|
      server = nil
      server = listen { |r| r.method == "POST" ? json(200, build.call(server.origin)) : status(204) }

      assert_raises(Fizzy::APIError) { client(server).uploads.upload(DATA, account_id: "999", filename: "a.png") }
      assert_empty server.of("PUT")
    end
  end

  def test_a_url_off_the_plain_http_policy_with_userinfo_or_not_absolute_is_refused_naming_at_most_its_origin
    {
      "http://storage.example.test/bucket/key?#{SECRET}" => "http://storage.example.test",
      "/rails/active_storage/disk/TOKEN/a?#{SECRET}" => nil,
      "ftp://storage.example.test/key?#{SECRET}" => nil,
      "https://user:hunter2@storage.example.test/key?#{SECRET}" => "https://storage.example.test",
      "https://storage.example.test:99999/key?#{SECRET}" => nil,
      "http://[::1/key?#{SECRET}" => nil
    }.each do |url, origin|
      server = listen { |r| r.method == "POST" ? json(200, answer(url)) : status(204) }

      error = assert_raises(Fizzy::UsageError, url) do
        client(server).uploads.upload(DATA, account_id: "999", filename: "a.png")
      end
      assert_includes error.message, "direct_upload.url"
      assert_includes error.message, origin if origin
      refute_includes error.full_message(highlight: false), "SECRETSIG"
      refute_includes error.full_message(highlight: false), "hunter2"
      assert_equal 1, server.requests.size, url
    end
  end

  # The storage hop's plain-http rule is the client's own base-URL rule: a
  # listed development host may take the PUT over http, an unlisted one is
  # refused before any PUT.
  def test_plain_http_storage_follows_the_clients_development_http_hosts
    stubs = Faraday::Adapter::Test::Stubs.new
    seen = []
    stubs.put(%r{/up}) do |env|
      seen << env.url.to_s
      [ 204, {}, "" ]
    end
    listed = "http://storage.dev.test:3006/up?#{SECRET}"
    unlisted = "http://other.dev.test:3006/up?#{SECRET}"
    url = listed
    server = listen { |r| r.method == "POST" ? json(200, answer(url)) : status(500) }
    dev_client = client(server, development_http_hosts: [ "Storage.Dev.Test" ],
      storage_faraday: ->(f) { f.adapter :test, stubs })

    uploaded = dev_client.uploads.upload(DATA, account_id: "999", filename: "a.png")
    refute_nil uploaded
    assert_equal [ listed ], seen

    url = unlisted
    error = assert_raises(Fizzy::UsageError) { dev_client.uploads.upload(DATA, account_id: "999", filename: "a.png") }
    assert_includes error.message, "http://other.dev.test:3006"
    refute_includes error.full_message(highlight: false), "SECRETSIG"
    assert_equal [ listed ], seen
    assert_empty server.of("PUT")
    assert_equal 2, server.of("POST").size
  end

  def test_a_userinfo_url_on_the_api_origin_is_refused
    server = nil
    server = listen do |r|
      r.method == "POST" ? json(200, answer(server.origin.sub("http://", "http://u:hunter2@") + "/up")) : status(204)
    end

    error = assert_raises(Fizzy::UsageError) { client(server).uploads.upload(DATA, account_id: "999", filename: "a") }
    refute_includes error.message, "hunter2"
    assert_equal 1, server.requests.size
  end

  # -- no credential on the storage hop -----------------------------------------

  {
    "bearer" => -> { Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new("bearer-secret")) },
    "cookie" => -> { Fizzy::CookieAuth.new("session-secret") }
  }.each do |name, auth|
    define_method("test_no_credential_reaches_a_same_origin_put_under_#{name}_auth") do
      server = same_origin
      client(server, auth: auth.call).uploads.upload(DATA, account_id: "999", filename: "logo.png")

      create = server.one("POST")
      assert(create.header("Authorization") || create.header("Cookie"), "the create carries the credential")
      put = server.one("PUT")
      assert_nil put.header("Authorization")
      assert_nil put.header("Cookie")
      refute_match(/secret/, put.headers.inspect)
    end
  end

  def test_no_credential_reaches_the_put_under_an_app_executor_and_the_executor_sees_only_the_create
    server = same_origin
    seen = []
    default = Fizzy::DefaultExecutor.new(config: Fizzy::Config.new(base_url: server.origin),
      token_provider: Fizzy::StaticTokenProvider.new("bearer-secret"))
    executor = lambda do |request|
      seen << [ request.method, request.operation_id ]
      default.call(request)
    end
    client(server, executor: executor).uploads.upload(DATA, account_id: "999", filename: "logo.png")

    assert_equal [ [ "POST", "CreateDirectUpload" ] ], seen.map { |m, op| [ m.to_s.upcase, op ] }
    put = server.one("PUT")
    assert_nil put.header("Authorization")
    assert_equal DATA, put.body
  end

  def test_caller_request_options_reach_the_create_but_not_the_put
    server = same_origin
    configured = []
    options = Fizzy::RequestOptions.new(headers: { "X-Trace" => "trace-secret" },
      configure: ->(req) { configured << req.http_method })
    client(server).uploads.upload(DATA, account_id: "999", filename: "logo.png", request_options: options)

    assert_equal "trace-secret", server.one("POST").header("X-Trace")
    assert_nil server.one("PUT").header("X-Trace")
    assert_equal [ :post ], configured
  end

  def test_the_faraday_seams_middleware_never_sees_the_put
    server = same_origin
    seen = []
    seam = lambda do |conn|
      conn.request(:authorization, "Bearer", "middleware-secret")
      conn.use(Class.new(Faraday::Middleware) { define_method(:on_request) { |env| seen << env.method } })
    end
    client(server, faraday: seam).uploads.upload(DATA, account_id: "999", filename: "logo.png")

    assert_equal [ :post ], seen
    assert_nil server.one("PUT").header("Authorization")
  end

  # -- redirects ------------------------------------------------------------------

  def test_a_redirect_is_not_followed_and_is_an_api_error_carrying_its_status
    foreign = listen { |_| status(204) }
    server = same_origin(puts: [ status(307, "Location" => "#{foreign.origin}/elsewhere") ])

    error = assert_raises(Fizzy::APIError) do
      client(server).uploads.upload(DATA, account_id: "999", filename: "logo.png")
    end
    assert_equal 307, error.http_status
    assert_equal "api_error", error.code
    assert_empty foreign.requests
    assert_equal 1, server.of("PUT").size
  end

  # -- resends ----------------------------------------------------------------------

  def test_a_resend_sends_identical_bytes_and_headers_from_every_reopenable_source
    Tempfile.create("up") do |f|
      f.binmode
      f.write(DATA)
      f.flush
      io = StringIO.new("..#{DATA}")
      io.read(2)
      {
        "bytes" => DATA,
        "pathname" => Pathname.new(f.path),
        "seekable io" => io,
        "stream factory" => Fizzy::RequestBody.stream(length: 12) { StringIO.new(DATA) },
        "bytes with progress" => DATA
      }.each do |name, source|
        server = same_origin(puts: [ status(503, "Retry-After" => "0"), status(502), status(204) ])
        progress = []
        client(server).uploads.upload(source, account_id: "999", filename: "logo.png",
          on_progress: ->(sent, total) { progress << [ sent, total ] })

        puts = server.of("PUT")
        assert_equal 3, puts.size, name
        assert_equal [ DATA ] * 3, puts.map(&:body), name
        assert_equal 1, puts.map { |r| r.headers.sort }.uniq.size, "#{name}: every attempt's headers are the same"
        assert_equal [ 0, 12 ], progress[progress.index([ 12, 12 ]) + 1], "#{name}: a resend restarts progress"
        assert_equal [ 12, 12 ], progress.last, name
      end
    end
  end

  def test_an_unsized_stream_given_its_byte_size_uploads
    server = same_origin
    unsized = Fizzy::RequestBody.stream { StringIO.new(DATA) }
    client(server).uploads.upload(unsized, account_id: "999", filename: "a", byte_size: 12)

    assert_equal [ "12", DATA ], [ server.one("PUT").header("Content-Length"), server.one("PUT").body ]
  end

  def test_framing_headers_in_the_answer_are_not_sent
    server = nil
    server = listen do |request|
      if request.method == "POST"
        json(200, answer("#{server.origin}/up", headers: { "Content-Type" => "image/png", "Content-MD5" => MD5,
          "content-length" => "999", "Transfer-Encoding" => "chunked", "Host" => "evil.example",
          "Connection" => "upgrade" }))
      else
        status(204)
      end
    end
    client(server).uploads.upload(DATA, account_id: "999", filename: "a")

    put = server.one("PUT")
    assert_equal [ "12" ], put.headers.select { |k, _| k.casecmp?("content-length") }.map(&:last)
    refute put.chunked
    assert_nil put.header("Transfer-Encoding")
    assert_equal server.origin.delete_prefix("http://"), put.header("Host")
    refute_equal "upgrade", put.header("Connection")
    assert_equal DATA, put.body
  end

  def test_a_positive_retry_after_is_the_delay
    server = same_origin(puts: [ status(503, "Retry-After" => "2"), status(429, "Retry-After" => "3"), status(204) ])
    client = client(server)
    delays = []
    client.http.define_singleton_method(:sleep) { |seconds| delays << seconds }
    client.uploads.upload(DATA, account_id: "999", filename: "a")

    assert_equal [ 2, 3 ], delays
    assert_equal 3, server.of("PUT").size
  end

  def test_a_retry_after_past_the_ceiling_is_not_resent
    limit = Fizzy::Http::RETRY_AFTER_LIMIT_SECONDS
    [ 503, 429 ].product([ [ "86400", 86_400 ], [ "99999999999", limit ], [ "1234567890123456789012345", limit ],
                           [ "Fri, 31 Dec 9999 23:59:59 GMT", limit ] ])
      .each do |code, (retry_after, want)|
        server = same_origin(puts: [ status(code, "Retry-After" => retry_after), status(204) ])
        client = client(server)
        delays = []
        client.http.define_singleton_method(:sleep) { |seconds| delays << seconds }
        error = assert_raises(Fizzy::Error) { client.uploads.upload(DATA, account_id: "999", filename: "a") }

        assert_equal code, error.http_status
        assert_equal want, error.retry_after, "#{code} Retry-After #{retry_after}"
        assert_equal "Try again in #{want} seconds", error.hint
        assert_empty delays, "#{code} Retry-After #{retry_after}"
        assert_equal 1, server.of("PUT").size
      end
  end

  def test_429_and_network_failures_are_resent_but_500_is_not
    server = same_origin(puts: [ status(429, "Retry-After" => "0"), status(204) ])
    client(server).uploads.upload(DATA, account_id: "999", filename: "a")
    assert_equal 2, server.of("PUT").size

    server = same_origin(puts: [ status(500), status(204) ])
    error = assert_raises(Fizzy::APIError) { client(server).uploads.upload(DATA, account_id: "999", filename: "a") }
    assert_equal 500, error.http_status
    assert_equal 1, server.of("PUT").size
  end

  def test_retry_disabled_is_one_put
    server = same_origin(puts: [ status(503), status(204) ])
    error = assert_raises(Fizzy::APIError) do
      client(server, max_retries: 1).uploads.upload(DATA, account_id: "999", filename: "a")
    end

    assert_equal 503, error.http_status
    assert_equal 1, server.of("PUT").size
  end

  def test_attempts_are_capped_at_max_retries
    server = same_origin(puts: [ status(503) ] * 5)
    assert_raises(Fizzy::APIError) do
      client(server, max_retries: 3).uploads.upload(DATA, account_id: "999", filename: "a")
    end

    assert_equal 3, server.of("PUT").size
  end

  def test_the_create_is_not_retried_by_the_composite
    server = listen { |_| status(503) }
    assert_raises(Fizzy::APIError) { client(server).uploads.upload(DATA, account_id: "999", filename: "a") }

    assert_equal 1, server.requests.size
  end

  def test_the_put_never_rides_the_api_adapter_or_its_construction_args
    server = same_origin
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.post("/999/rails/active_storage/direct_uploads") do
      [ 200, { "Content-Type" => "application/json" }, JSON.generate(answer("#{server.origin}/up?#{SECRET}")) ]
    end
    client(server, faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(DATA, account_id: "999", filename: "a")

    stubs.verify_stubbed_calls
    assert_empty server.of("POST"), "the create went through the app's adapter"
    put = server.one("PUT")
    assert_equal DATA, put.body
  end

  def test_an_opted_in_storage_adapter_carries_the_put
    stubs = Faraday::Adapter::Test::Stubs.new
    seen = []
    stubs.put(%r{/up}) do |env|
      seen << [ env.url.to_s, env.request_headers["Authorization"] ]
      [ 204, {}, "" ]
    end
    server_answer = nil
    server = listen do |request|
      request.method == "POST" ? json(200, server_answer = answer("#{server.origin}/up")) : status(500)
    end
    client(server, storage_faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(DATA, account_id: "999",
      filename: "a")

    assert_equal [ [ "#{server.origin}/up", nil ] ], seen
    assert_empty server.of("PUT")
    refute_nil server_answer
  end

  def test_a_same_length_edit_since_the_hash_is_refused_by_storage_and_not_resent
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      StringIO.new(opens == 1 ? DATA : "HELLO UPLOAD")
    end
    server = checking_storage

    error = assert_raises(Fizzy::ValidationError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_equal 422, error.http_status
    assert_equal "The file sent didn't match the size, type or checksum its upload was created with.", error.hint
    assert_equal [ "HELLO UPLOAD" ], server.of("PUT").map(&:body), "one PUT, no resend"
    assert_equal 2, opens
  end

  def test_a_source_shorter_on_the_put_is_a_usage_error_and_not_resent
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      StringIO.new(opens == 1 ? DATA.dup : "hello")
    end
    server = same_origin(puts: [ status(204), status(204) ])

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "changed after it was hashed"
    assert_equal 2, opens, "hash and the probe the first PUT sent: no resend"
    assert_operator server.of("PUT").size, :<=, 1
  end

  def test_a_source_read_error_on_the_put_is_a_usage_error_and_not_resent
    big = Random.new(5).bytes(100 * 1024)
    opens = 0
    stream = Fizzy::RequestBody.stream(length: big.bytesize) do
      opens += 1
      opens == 1 ? StringIO.new(big) : FailingRead.new(big.byteslice(0, 64 * 1024))
    end
    server = same_origin(puts: [ status(204), status(204) ])

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "failed while it was read"
    assert_equal 2, opens, "hash and the probe the first PUT sent: no resend"
    assert_operator server.of("PUT").size, :<=, 1
  end

  def test_a_reopening_that_raises_on_a_resend_is_a_usage_error_and_not_resent
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      raise Errno::ENOENT, "gone" if opens == 3

      StringIO.new(DATA)
    end
    server = same_origin(puts: [ status(503, "Retry-After" => "0"), status(204) ])

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "failed while it was read (Errno::ENOENT)"
    assert_equal 3, opens, "hash, the first PUT's probe, then the resend's opening: no further resend"
    assert_equal 1, server.of("PUT").size
  end

  def test_the_probe_opening_feeds_the_first_put
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      StringIO.new(DATA)
    end
    server = same_origin
    client(server).uploads.upload(stream, account_id: "999", filename: "a")

    assert_equal 2, opens
    assert_equal DATA, server.one("PUT").body
  end

  def test_a_source_that_cannot_open_twice_fails_before_the_create
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      raise IOError, "gone" if opens > 1

      StringIO.new(DATA)
    end
    server = same_origin

    assert_raises(IOError) { client(server).uploads.upload(stream, account_id: "999", filename: "a") }
    assert_empty server.requests
  end

  def test_a_second_opening_that_reads_nothing_fails_before_the_create
    ios = []
    stream = Fizzy::RequestBody.stream(length: 12) do
      StringIO.new(ios.empty? ? DATA.dup : "").tap { |io| ios << io }
    end
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "empty when opened again"
    assert_empty server.requests
    assert_equal 2, ios.size
    assert(ios.all?(&:closed?))
  end

  def test_a_second_opening_already_at_eof_fails_before_the_create
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      StringIO.new(DATA.dup).tap { |io| io.read if opens > 1 }
    end
    server = same_origin

    assert_raises(Fizzy::UsageError) { client(server).uploads.upload(stream, account_id: "999", filename: "a") }
    assert_empty server.requests
  end

  def test_an_opener_that_returns_the_same_reader_twice_is_a_usage_error_before_the_create
    io = StringIO.new(DATA.dup)
    stream = Fizzy::RequestBody.stream(length: 12) { io }
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "can't be read when opened again"
    assert_empty server.requests
  end

  def test_an_empty_source_that_gains_bytes_before_its_second_opening_fails_before_the_create
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 0) do
      opens += 1
      StringIO.new(opens == 1 ? "" : DATA.dup)
    end
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "has bytes when opened again"
    assert_empty server.requests
  end

  def test_an_empty_source_whose_opener_returns_the_same_reader_twice_fails_before_the_create
    io = StringIO.new(+"")
    stream = Fizzy::RequestBody.stream(length: 0) { io }
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "can't be read when opened again"
    assert_empty server.requests
  end

  def test_a_close_that_fails_after_an_unreadable_second_opening_keeps_the_usage_error
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      opens == 1 ? StringIO.new(DATA.dup) : Unreadable.new
    end
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "can't be read when opened again"
    assert_empty server.requests
  end

  def test_a_close_that_fails_after_an_empty_second_opening_keeps_the_usage_error
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      opens == 1 ? StringIO.new(DATA.dup) : Unreadable.new(read: "")
    end
    server = same_origin

    error = assert_raises(Fizzy::UsageError) do
      client(server).uploads.upload(stream, account_id: "999", filename: "a")
    end
    assert_includes error.message, "empty when opened again"
    assert_empty server.requests
  end

  def test_an_empty_source_whose_second_opening_fails_to_close_still_uploads
    opens = 0
    closed_with = nil
    server = same_origin
    stream = Fizzy::RequestBody.stream(length: 0) do
      opens += 1
      opens == 1 ? StringIO.new(+"") : Unreadable.new(eof: true, on_close: -> { closed_with = server.requests.size })
    end

    uploaded = client(server).uploads.upload(stream, account_id: "999", filename: "a")
    assert_equal "signed-123", uploaded.signed_id
    assert_equal "", server.one("PUT").body
    assert_equal 0, closed_with, "closed once its end was confirmed, before the create"
  end

  def test_a_source_whose_sent_opening_fails_to_close_still_uploads
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      opens == 1 ? StringIO.new(DATA.dup) : Unreadable.new(read: DATA.dup)
    end
    server = same_origin

    uploaded = client(server).uploads.upload(stream, account_id: "999", filename: "a")
    assert_equal "signed-123", uploaded.signed_id
    assert_equal DATA, server.one("PUT").body
  end

  def test_a_probe_opening_that_fails_to_close_keeps_the_create_error
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      opens == 1 ? StringIO.new(DATA.dup) : Unreadable.new(read: DATA.dup)
    end
    server = listen { |_| status(422) }

    assert_raises(Fizzy::ValidationError) { client(server).uploads.upload(stream, account_id: "999", filename: "a") }
  end

  # A reader whose read fails (or answers +read+, or is at its end) and whose close fails.
  class Unreadable
    def initialize(read: nil, eof: false, on_close: nil)
      @read = read && StringIO.new(read)
      @eof = eof
      @on_close = on_close
    end

    def read(*args)
      if @eof
        nil
      else
        @read ? @read.read(*args) : raise(IOError, "not opened for reading")
      end
    end

    def close
      @on_close&.call
      raise IOError, "close failed"
    end
  end

  def test_the_probe_chunk_is_sent_first_and_once_with_progress
    big = Random.new(7).bytes(150 * 1024)
    opens = 0
    stream = Fizzy::RequestBody.stream(length: big.bytesize) do
      opens += 1
      StringIO.new(big)
    end
    seen = []
    server = same_origin
    client(server).uploads.upload(stream, account_id: "999", filename: "a",
      on_progress: ->(sent, total) { seen << [ sent, total ] })

    assert_equal 2, opens
    assert_equal big, server.one("PUT").body.b
    assert_equal [ big.bytesize, big.bytesize ], seen.last
  end

  def test_the_probe_opening_is_closed_when_the_create_fails
    ios = []
    stream = Fizzy::RequestBody.stream(length: 12) { StringIO.new(DATA).tap { |io| ios << io } }
    server = listen { |_| status(422) }

    assert_raises(Fizzy::ValidationError) { client(server).uploads.upload(stream, account_id: "999", filename: "a") }
    assert_equal 2, ios.size
    assert(ios.all?(&:closed?))
  end

  def test_a_create_answer_that_is_not_json_is_an_api_error_that_quotes_none_of_it
    server = listen do |request|
      text = "{\"direct_upload\":{\"url\":\"https://s.example/k?#{SECRET}\""
      request.method == "POST" ? "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{text.bytesize}\r\nConnection: close\r\n\r\n#{text}" : status(204)
    end
    error = assert_raises(Fizzy::APIError) { client(server).uploads.upload(DATA, account_id: "999", filename: "a") }

    assert_nil error.cause
    assert_nil Exception.instance_method(:cause).bind_call(error)
    refute_includes error.full_message(highlight: false), "SECRETSIG"
    assert_empty server.of("PUT")
  end

  def test_a_source_longer_than_it_was_hashed_sends_exactly_its_declared_bytes
    opens = 0
    stream = Fizzy::RequestBody.stream(length: 12) do
      opens += 1
      StringIO.new(opens == 1 ? DATA : "#{DATA} and more bytes")
    end
    server = checking_storage

    uploaded = client(server).uploads.upload(stream, account_id: "999", filename: "a")
    put = server.one("PUT")
    assert_equal "12", put.header("Content-Length")
    assert_equal DATA, put.body
    assert_equal "signed-123", uploaded.signed_id
  end

  # -- the URL is a credential -------------------------------------------------------

  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :calls

    def initialize = @calls = []
    def on_operation_start(*args) = @calls << [ :operation_start, args ]
    def on_operation_end(*args) = @calls << [ :operation_end, args ]
    def on_request_start(*args) = @calls << [ :request_start, args ]
    def on_request_end(*args) = @calls << [ :request_end, args ]
    def on_retry(*args) = @calls << [ :retry, args ]
  end

  def test_a_refused_put_is_mapped_hinted_and_never_renders_the_signed_url_in_errors_hooks_or_logs
    hints = {
      403 => [ Fizzy::ForbiddenError, "The storage service refused the upload: its URL has expired, or the request " \
                                      "didn't match the size, type or checksum it was made for. Start a new upload." ],
      404 => [ Fizzy::NotFoundError, "The upload's URL has expired or was never valid. Start a new upload." ],
      422 => [ Fizzy::ValidationError, "The file sent didn't match the size, type or checksum its upload was created with." ]
    }
    hints.each do |code, (klass, hint)|
      log = StringIO.new
      hooks = Fizzy::ChainHooks.new(RecordingHooks.new, Fizzy::LoggerHooks.new(Logger.new(log)))
      server = same_origin(puts: [ status(code, "X-Echo" => SECRET) ])
      error = assert_raises(klass) do
        client(server, hooks: hooks).uploads.upload(DATA, account_id: "999", filename: "a")
      end

      assert_equal hint, error.hint
      assert_equal code, error.http_status
      assert_equal 1, server.of("PUT").size, "#{code} is not resent"
      [ error.message, error.inspect, error.full_message(highlight: false), error.hint, log.string,
        hooks.instance_variable_get(:@hooks).first.calls.inspect ].each do |text|
        refute_includes text, "SECRETSIG"
        refute_includes text, "/rails/active_storage/disk"
      end
      assert_nil error.cause
    end
  end

  def test_a_transport_failure_naming_the_url_is_resent_and_scrubbed
    stubs = Faraday::Adapter::Test::Stubs.new
    origin = "https://fizzy.do"
    url = "https://storage.example.test/bucket/key?#{SECRET}"
    stubs.post("/999/rails/active_storage/direct_uploads") { [ 200, { "Content-Type" => "application/json" }, JSON.generate(answer(url)) ] }
    attempts = 0
    stubs.put(url) do
      attempts += 1
      raise Faraday::ConnectionFailed, "could not reach #{url}"
    end
    hooks = RecordingHooks.new
    config = Fizzy::Config.new(base_url: origin, max_retries: 2, base_delay: 0.0, max_jitter: 0.0)
    client = Fizzy::Client.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("t"), hooks: hooks,
      faraday: ->(f) { f.adapter :test, stubs }, storage_faraday: ->(f) { f.adapter :test, stubs })

    error = assert_raises(Fizzy::NetworkError) { client.uploads.upload(DATA, account_id: "999", filename: "a") }
    assert_equal 2, attempts
    assert_nil error.cause
    assert_nil Exception.instance_method(:cause).bind_call(error)
    assert_includes error.message, "https://storage.example.test"
    [ error.message, error.inspect, error.full_message(highlight: false), hooks.calls.inspect ].each do |text|
      refute_includes text, "SECRETSIG"
    end
    refute(hooks.calls.any? { |kind, _| kind == :retry }, "the storage hop fires no retry hook")
  end

  def test_the_signed_query_goes_out_byte_for_byte
    query = "b=2&a=1&a=0&X-Amz-Credential=AK%2F20261208%2Fus-east-1&empty=&#{SECRET}"
    server = same_origin(path: "/bucket/key%20name?#{query}")
    client(server).uploads.upload(DATA, account_id: "999", filename: "a")

    assert_equal "/bucket/key%20name?#{query}", server.one("PUT").target
  end
  # A storage service that checks the body as Disk and S3 do: a body whose
  # MD5 is not the Content-MD5 the create answered is answered 422.
  def checking_storage
    server = nil
    server = listen do |request|
      if request.method == "POST"
        json(200, answer("#{server.origin}/up?#{SECRET}"))
      else
        Fizzy::ContentMD5.of(request.body) == request.header("Content-MD5") ? status(204) : status(422)
      end
    end
  end

  # A source that yields +good+ and then fails to read.
  class FailingRead
    def initialize(good)
      @io = StringIO.new(good)
    end

    def read(*args)
      chunk = @io.read(*args)
      raise IOError, "disk went away" if chunk.nil? || chunk.empty?

      chunk
    end

    def close = nil
  end

  # A caller's adapter that reads the body, hits the source's read error and
  # wraps it as a connection failure: the source's failure still decides,
  # and it is not resent.
  def test_a_source_read_error_an_opted_in_adapter_wraps_as_its_own_is_not_resent
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.put(%r{/up}) do |env|
      begin
        env.body.read
      rescue IOError
        nil
      end
      raise Faraday::ConnectionFailed, "wrapped"
    end
    server = nil
    server = listen { |request| request.method == "POST" ? json(200, answer("#{server.origin}/up")) : status(500) }
    big = Random.new(3).bytes(100 * 1024)
    opens = 0
    stream = Fizzy::RequestBody.stream(length: big.bytesize) do
      opens += 1
      opens == 1 ? StringIO.new(big) : FailingRead.new(big.byteslice(0, 64 * 1024))
    end

    error = assert_raises(Fizzy::UsageError) do
      client(server, storage_faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(stream,
        account_id: "999", filename: "a")
    end
    assert_includes error.message, "failed while it was read"
    assert_equal 2, opens, "hash and the probe the first PUT sent: no resend"
  end

  # An adapter that answers 2xx without reading the body: storage's 2xx is
  # the upload's success.
  def test_a_2xx_from_an_opted_in_adapter_that_never_read_the_body_is_success
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.put(%r{/up}) { [ 201, {}, "" ] }
    server = nil
    server = listen { |request| request.method == "POST" ? json(200, answer("#{server.origin}/up")) : status(500) }
    stream = Fizzy::RequestBody.stream(length: 12) { StringIO.new(DATA.dup) }

    uploaded = client(server, storage_faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(stream,
      account_id: "999", filename: "a")
    assert_equal "signed-123", uploaded.signed_id
  end

  # An opted-in adapter that reads the body with no length gets every byte,
  # past the probe's first chunk.
  def test_an_opted_in_adapter_reading_with_no_length_gets_the_whole_of_a_large_body
    big = Random.new(11).bytes(200 * 1024)
    stubs = Faraday::Adapter::Test::Stubs.new
    read = nil
    stubs.put(%r{/up}) do |env|
      read = env.body.read
      [ 204, {}, "" ]
    end
    server = nil
    server = listen { |request| request.method == "POST" ? json(200, answer("#{server.origin}/up")) : status(500) }
    stream = Fizzy::RequestBody.stream(length: big.bytesize) { StringIO.new(big) }
    progress = []

    client(server, storage_faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(stream,
      account_id: "999", filename: "a", on_progress: ->(sent, total) { progress << [ sent, total ] })
    assert_equal big.bytesize, read.bytesize
    assert_equal big, read
    assert_equal [ big.bytesize, big.bytesize ], progress.last
  end

  def test_the_exact_reader_follows_io_read_at_its_end_and_cuts_a_longer_source
    reader = Fizzy::RequestBody::ExactReader.new(
      Fizzy::RequestBody::Prefixed.new("ab".b, StringIO.new("cdefgh")), length: 5, on_progress: nil)

    assert_equal "", reader.read(0)
    assert_equal "abcde", reader.read
    assert_equal "", reader.read
    assert_nil reader.read(1)
    assert_equal "", reader.read(0)
    assert_nil reader.failure
  end

  def test_the_exact_reader_records_a_short_source
    reader = Fizzy::RequestBody::ExactReader.new(StringIO.new("abc"), length: 5, on_progress: nil)

    assert_raises(Fizzy::RequestBody::ExactReader::SourceShort) { reader.read }
    assert_kind_of Fizzy::RequestBody::ExactReader::SourceShort, reader.failure
  end

  # The same opted-in adapter reading the whole of an unchanged body: its 2xx
  # is the upload's success.
  def test_an_opted_in_adapter_that_read_every_byte_succeeds
    stubs = Faraday::Adapter::Test::Stubs.new
    read = nil
    stubs.put(%r{/up}) do |env|
      read = env.body.read
      [ 204, {}, "" ]
    end
    server = nil
    server = listen { |request| request.method == "POST" ? json(200, answer("#{server.origin}/up")) : status(500) }
    stream = Fizzy::RequestBody.stream(length: 12) { StringIO.new(DATA.dup) }

    uploaded = client(server, storage_faraday: ->(f) { f.adapter :test, stubs }).uploads.upload(stream,
      account_id: "999", filename: "a")
    assert_equal "signed-123", uploaded.signed_id
    assert_equal DATA, read
  end
end
