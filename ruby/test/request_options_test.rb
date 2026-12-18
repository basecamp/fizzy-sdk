# frozen_string_literal: true

require_relative "test_helper"
require "webmock"

# Per-call request options (README, "Request options"; basecamp-sdk SPEC §13):
# the options a caller attaches to one call reach the transport on every
# request that call makes, and only caller headers ever reach the wire.
class FizzyRequestOptionsTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  TOKEN = "test-token"

  # Refreshes once per call, for the 401 replay cases.
  class RefreshingProvider
    include Fizzy::TokenProvider

    attr_reader :refresh_count

    def initialize
      @refresh_count = 0
    end

    def access_token = "token-#{@refresh_count}"
    def refreshable? = true

    def refresh
      @refresh_count += 1
      true
    end
  end

  # Stands in for an app's own Faraday adapter: records the options each
  # request carried in its context, then sends it as Net::HTTP would (so
  # WebMock still answers it).
  class RecordingAdapter < Faraday::Adapter::NetHttp
    class << self
      attr_accessor :seen
    end

    def call(env)
      self.class.seen << env.request.context&.[](Fizzy::RequestOptions::CONTEXT_KEY)
      super
    end
  end

  # Records every request's start and end.
  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :events

    def initialize
      @events = []
    end

    def on_request_start(info) = @events << [ :start, info.url ]
    def on_request_end(info, result) = @events << [ :end, info.url, result.error ]
  end

  # A key the app owns: nothing else can collide with it.
  APP_KEY = Object.new.freeze
  SECRET_VALUE = "value-that-must-never-reach-the-wire"
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  BOARD = { "id" => "1", "name" => "B" }.freeze

  # The app's transport, installed through the client's Faraday seam.
  SEAM = ->(conn) { conn.adapter RecordingAdapter }

  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
    RecordingAdapter.seen = []
    @config = Fizzy::Config.new(base_url: BASE, max_retries: 3, base_delay: 0.001, max_jitter: 0.0)
    @http = Fizzy::Http.new(config: @config, token_provider: provider, faraday: SEAM)
  end

  def teardown
    WebMock.reset!
    WebMock::CallbackRegistry.reset
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def provider = Fizzy::StaticTokenProvider.new(TOKEN)

  def client(**kwargs)
    Fizzy::Client.new(config: @config, token_provider: provider, faraday: SEAM, **kwargs)
  end

  def options(**kwargs)
    Fizzy::RequestOptions.new(values: { APP_KEY => SECRET_VALUE }, headers: { "X-Request-Tag" => "tag" }, **kwargs)
  end

  def url(path) = "#{BASE}#{path}"

  def assert_every_request_carries(opts, count)
    assert_equal count, RecordingAdapter.seen.size
    RecordingAdapter.seen.each { |seen| assert_same opts, seen }
    assert_requested(:any, %r{\A#{Regexp.escape(BASE)}/}, headers: { "X-Request-Tag" => "tag" }, times: count)
  end

  def test_every_retry_attempt_carries_the_options
    stub_request(:get, url("/a.json")).to_return({ status: 503 }, { status: 200, body: "{}", headers: JSON_HEADERS })
    opts = options

    @http.get("/a.json", request_options: opts)

    assert_every_request_carries(opts, 2)
  end

  def test_a_network_error_retry_carries_the_options
    stub_request(:get, url("/a.json")).to_raise(Errno::ECONNREFUSED).then
      .to_return(status: 200, body: "{}", headers: JSON_HEADERS)
    opts = options

    @http.get("/a.json", request_options: opts)

    assert_every_request_carries(opts, 2)
  end

  def test_every_page_of_a_walk_carries_the_options
    stub_request(:get, url("/p.json"))
      .to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS.merge("Link" => "<#{BASE}/p.json?page=2>; rel=\"next\""))
    stub_request(:get, url("/p.json?page=2")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    opts = options

    assert_equal 2, @http.paginate("/p.json", request_options: opts).to_a.size

    assert_every_request_carries(opts, 2)
  end

  def test_a_lazy_walk_keeps_the_options_and_refuses_a_stray_hash_at_the_call
    stub_request(:get, url("/p.json")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    opts = options
    enum = @http.paginate("/p.json", request_options: opts)

    2.times { enum.to_a }

    assert_every_request_carries(opts, 2)
    assert_raises(Fizzy::UsageError) { @http.paginate("/p.json", request_options: { headers: {} }) }
  end

  def test_a_page_read_and_its_continuation_carry_the_options
    stub_request(:get, url("/p.json"))
      .to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS.merge("Link" => "<#{BASE}/p.json?page=2>; rel=\"next\""))
    stub_request(:get, url("/p.json?page=2")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    opts = options

    page = @http.read_page("/p.json", request_options: opts)
    @http.read_page("/p.json", continuation: page.next, request_options: opts)

    assert_every_request_carries(opts, 2)
  end

  def test_the_get_refresh_replay_carries_the_options
    refreshing = RefreshingProvider.new
    http = Fizzy::Http.new(config: @config, token_provider: refreshing, faraday: SEAM)
    stub_request(:get, url("/a.json")).to_return({ status: 401 }, { status: 200, body: "{}", headers: JSON_HEADERS })
    opts = options

    http.get("/a.json", request_options: opts)

    assert_equal 1, refreshing.refresh_count
    assert_every_request_carries(opts, 2)
  end

  def test_the_mutation_refresh_replay_carries_the_options
    refreshing = RefreshingProvider.new
    http = Fizzy::Http.new(config: @config, token_provider: refreshing, faraday: SEAM)
    stub_request(:post, url("/a.json")).to_return({ status: 401 }, { status: 201, body: "{}", headers: JSON_HEADERS })
    opts = options

    http.post("/a.json", body: { "x" => 1 }, request_options: opts)

    assert_equal 1, refreshing.refresh_count
    assert_every_request_carries(opts, 2)
  end

  def test_configure_runs_on_every_attempt_after_the_sdk_headers
    seen = []
    opts = options(configure: lambda { |req|
      seen << req.headers.to_h.slice("Authorization", "User-Agent", "Accept", "Content-Type", "X-Request-Tag")
      req.headers["X-Configured"] = "yes"
    })
    stub_request(:post, url("/a.json")).to_return(status: 201, body: "{}", headers: JSON_HEADERS)
    stub_request(:get, url("/b.json")).to_return({ status: 503 }, { status: 200, body: "{}", headers: JSON_HEADERS })

    @http.post("/a.json", body: { "x" => 1 }, request_options: opts)
    @http.get("/b.json", request_options: opts)

    assert_equal 3, seen.size
    assert_equal "Bearer #{TOKEN}", seen.first["Authorization"]
    assert_equal Fizzy::Http::USER_AGENT, seen.first["User-Agent"]
    assert_equal "application/json", seen.first["Content-Type"]
    assert_equal "tag", seen.first["X-Request-Tag"]
    assert_requested(:post, url("/a.json"), headers: { "X-Configured" => "yes", "Content-Type" => "application/json" },
      body: '{"x":1}')
    assert_requested(:get, url("/b.json"), headers: { "X-Configured" => "yes" }, times: 2)
  end

  def test_configure_can_change_an_owned_header
    opts = Fizzy::RequestOptions.new(configure: ->(req) { req.headers["Accept"] = "application/vnd.test" })
    stub_request(:get, url("/a.json")).to_return(status: 200, body: "{}", headers: JSON_HEADERS)

    @http.get("/a.json", request_options: opts)

    assert_requested(:get, url("/a.json"), headers: { "Accept" => "application/vnd.test" })
  end

  def test_a_caller_header_replaces_a_same_named_header_in_any_case
    opts = Fizzy::RequestOptions.new(headers: { "x-request-tag" => "lower" })
    stub_request(:get, url("/a.json")).to_return(status: 200, body: "{}", headers: JSON_HEADERS)

    @http.get("/a.json", request_options: opts)

    assert_requested(:get, url("/a.json"), headers: { "X-Request-Tag" => "lower" })
  end

  def test_owned_headers_cookie_included_are_refused_case_insensitively
    %w[Authorization authorization Cookie COOKIE cookie USER-AGENT Accept content-type].each do |name|
      error = assert_raises(Fizzy::UsageError, name) { Fizzy::RequestOptions.new(headers: { name => "x" }) }
      assert_equal "usage", error.code
    end
  end

  def test_transport_headers_are_refused
    %w[Host content-length Transfer-Encoding connection Keep-Alive upgrade Expect te Trailer].each do |name|
      error = assert_raises(Fizzy::UsageError, name) { Fizzy::RequestOptions.new(headers: { name => "x" }) }
      assert_equal "usage", error.code
    end
  end

  def test_unsafe_header_names_and_values_are_refused
    [ { "X-Tag" => "a\r\nX-Injected: 1" }, { "X-Tag" => "a\nb" }, { "X-Tag" => "a\0b" },
      { "Bad Name" => "v" }, { "Bad:Name" => "v" }, { "" => "v" }, { "X-Tag" => 1 },
      { "X-Tag" => (+"a\r\n\xFF").force_encoding("UTF-8") }, { (+"X\xFF").force_encoding("UTF-8") => "v" } ].each do |headers|
      assert_raises(Fizzy::UsageError, headers.inspect) { Fizzy::RequestOptions.new(headers: headers) }
    end
  end

  def test_header_names_differing_only_by_case_are_refused
    [ { "X-Trace" => "a", "x-trace" => "b" }, { "X-Trace" => "a", "X-TRACE": "b" },
      { "X-Trace" => "a", "X-Trace": "b" } ].each do |headers|
      error = assert_raises(Fizzy::UsageError, headers.inspect) { Fizzy::RequestOptions.new(headers: headers) }
      assert_equal "usage", error.code
    end
    assert_equal({ "X-Trace" => "a", "X-Other" => "b" }, \
      Fizzy::RequestOptions.new(headers: { "X-Trace" => "a", "X-Other" => "b" }).headers)
  end

  def test_headers_are_copied_when_validated
    headers = { "X-Tag" => +"a" }
    opts = Fizzy::RequestOptions.new(headers: headers)
    headers["X-Tag"] << "b"
    headers["X-Other"] = "c"

    assert_equal({ "X-Tag" => "a" }, opts.headers)
  end

  def test_a_value_that_is_not_request_options_is_a_usage_error_before_any_request
    stub_request(:any, /.*/)
    c = client

    [ -> { c.boards.list(account_id: "1", request_options: { headers: {} }) },
      -> { c.boards.get(account_id: "1", board_id: "2", request_options: { headers: {} }) },
      -> { c.boards.list_page(account_id: "1", request_options: { headers: {} }) },
      -> { c.boards.create(account_id: "1", name: "x", request_options: { headers: {} }) } ].each do |call|
      assert_equal "usage", assert_raises(Fizzy::UsageError) { call.call }.code
    end
    assert_not_requested(:any, /.*/)
  end

  def test_empty_options_change_nothing
    stub_request(:post, url("/a.json")).to_return(status: 201, body: "{}", headers: JSON_HEADERS)
    captured = []
    WebMock.after_request { |req, _| captured << [ req.headers, req.body, req.uri.to_s ] }

    @http.post("/a.json", body: { "x" => 1 })
    @http.post("/a.json", body: { "x" => 1 }, request_options: Fizzy::RequestOptions.new)

    assert_equal [ nil, nil ], RecordingAdapter.seen
    assert_equal captured[0], captured[1]
  end

  def test_values_never_reach_the_wire_and_do_not_persist
    stub_request(:post, url("/a.json")).to_return(status: 201, body: "{}", headers: JSON_HEADERS)
    wire = []
    WebMock.after_request { |req, _| wire << [ req.headers.to_a.flatten, req.body, req.uri.to_s ].flatten.join("\n") }

    @http.post("/a.json", body: { "x" => 1 }, request_options: options)
    @http.post("/a.json", body: { "x" => 1 })

    wire.each { |text| refute_includes text, SECRET_VALUE }
    assert_includes wire[0], "tag"
    refute_includes wire[1], "X-Request-Tag"
    assert_nil RecordingAdapter.seen[1]
  end

  def test_generated_operations_carry_the_options_through_every_page
    c = client
    stub_request(:get, url("/1/boards.json"))
      .to_return(status: 200, body: [ BOARD ].to_json,
        headers: JSON_HEADERS.merge("Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\""))
    stub_request(:get, url("/1/boards.json?page=2")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    stub_request(:delete, url("/1/boards/7")).to_return(status: 204)
    stub_request(:get, url("/my/identity.json")).to_return(status: 200, body: "{}", headers: JSON_HEADERS)
    opts = options

    c.boards.list(account_id: "1", request_options: opts).to_a
    c.boards.delete(account_id: "1", board_id: "7", request_options: opts)
    c.identity.me(request_options: opts)

    assert_every_request_carries(opts, 4)
  end

  def test_raw_uploads_carry_the_options
    stub_request(:post, url("/1/up.json")).to_return(status: 201, body: "{}", headers: JSON_HEADERS)
    opts = options

    @http.post_raw("/1/up.json", body: "bytes", content_type: "text/plain", request_options: opts)

    assert_every_request_carries(opts, 1)
    assert_requested(:post, url("/1/up.json"), headers: { "Content-Type" => "text/plain" }, body: "bytes")
  end

  def test_options_on_a_raw_call_to_another_origin_are_refused_before_any_request
    stub_request(:any, /.*/)

    [ -> { @http.get("https://elsewhere.example/a.json", request_options: options) },
      -> { @http.post_raw("https://elsewhere.example/a.json", body: "b", content_type: "text/plain", request_options: options) } \
    ].each { |call| assert_equal "usage", assert_raises(Fizzy::UsageError) { call.call }.code }
    assert_empty RecordingAdapter.seen
    assert_not_requested(:any, /.*/)
  end

  # An app middleware installed through the seam reads the values on every
  # retry attempt and every page, with the stock adapter left in place.
  class AppValuesMiddleware < Faraday::Middleware
    class << self
      attr_accessor :policies
    end

    def on_request(env)
      options = env.request.context&.[](Fizzy::RequestOptions::CONTEXT_KEY)
      self.class.policies << [ env.url.to_s, options&.values&.[](APP_KEY), env.request_headers["Authorization"] ]
    end
  end

  def test_a_middleware_installed_through_the_seam_reads_values_on_each_retry_and_page
    AppValuesMiddleware.policies = []
    c = Fizzy::Client.new(config: @config, token_provider: provider, faraday: ->(conn) { conn.use AppValuesMiddleware })
    stub_request(:get, url("/1/boards.json"))
      .to_return({ status: 503 },
        { status: 200, body: [ BOARD ].to_json,
          headers: JSON_HEADERS.merge("Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\"") })
    stub_request(:get, url("/1/boards.json?page=2")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    opts = Fizzy::RequestOptions.new(values: { APP_KEY => :tagged })

    c.boards.list(account_id: "1", request_options: opts).to_a
    c.boards.list(account_id: "1").first

    seen = AppValuesMiddleware.policies
    assert_equal 4, seen.size
    assert_equal [ :tagged ] * 3, seen.first(3).map { |_, policy, _| policy }
    assert_equal url("/1/boards.json?page=2"), seen[2][0]
    assert_nil seen[3][1]
    seen.each { |_, _, auth| assert_equal "Bearer #{TOKEN}", auth }
    assert_empty RecordingAdapter.seen
  end

  def test_the_seam_must_be_callable
    assert_raises(ArgumentError) { Fizzy::Client.new(config: @config, token_provider: provider, faraday: :nope) }
  end

  def test_the_fizzy_client_factory_and_magic_link_flow_reach_the_seam
    stub_request(:get, url("/1/boards.json")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    stub_request(:post, url("/session.json"))
      .to_return(status: 201, body: { "pending_authentication_token" => "p" }.to_json, headers: JSON_HEADERS)
    stub_request(:post, url("/session/magic_link.json"))
      .to_return(status: 200, body: { "session_token" => "s" }.to_json, headers: JSON_HEADERS)
    opts = options

    [ Fizzy.client(access_token: "t", base_url: BASE, faraday: SEAM),
      Fizzy.client(auth: Fizzy::CookieAuth.new("s"), base_url: BASE, faraday: SEAM) \
    ].each { |c| c.boards.list(account_id: "1", request_options: opts).to_a }
    flow = Fizzy::MagicLinkFlow.new(base_url: BASE, faraday: SEAM)
    flow.create_session(email_address: "a@example.com", request_options: opts)
    flow.redeem(code: "123456", request_options: opts)

    assert_every_request_carries(opts, 4)
  end

  def test_configure_that_changes_the_method_is_refused_and_nothing_is_sent
    stub_request(:any, /.*/)
    opts = Fizzy::RequestOptions.new(configure: ->(req) { req.http_method = :delete })

    error = assert_raises(Fizzy::UsageError) { @http.get("/a.json", request_options: opts) }

    assert_equal "usage", error.code
    assert_match(/method/, error.message)
    assert_nil error.cause
    assert_empty RecordingAdapter.seen
    assert_not_requested(:any, /.*/)
  end

  def test_configure_that_moves_the_request_to_another_origin_is_refused_and_nothing_is_sent
    stub_request(:any, /.*/)

    [ "https://evil.example/a.json", "http://fizzy.do/a.json", "https://fizzy.do:8443/a.json" ].each do |target|
      calls = 0
      opts = Fizzy::RequestOptions.new(configure: lambda { |req|
        calls += 1
        req.path = target
      })
      error = assert_raises(Fizzy::UsageError, target) { @http.get("/a.json", request_options: opts) }
      assert_equal "usage", error.code
      assert_equal 1, calls, "refused on the first attempt, not retried: #{target}"
    end

    assert_empty RecordingAdapter.seen
    assert_not_requested(:any, /.*/)
  end

  def test_a_configure_refusal_ends_the_request_once_in_the_hooks
    hooks = RecordingHooks.new
    http = Fizzy::Http.new(config: @config, token_provider: provider, hooks: hooks, faraday: SEAM)
    opts = Fizzy::RequestOptions.new(configure: ->(req) { req.path = "https://evil.example/a.json" })

    error = assert_raises(Fizzy::UsageError) { http.post_raw("/a.json", body: "b", content_type: "text/plain", request_options: opts) }

    assert_equal [ :start, :end ], hooks.events.map(&:first)
    assert_same error, hooks.events.last.last
  end

  def test_an_off_origin_redirect_with_options_ends_the_request_once
    hooks = RecordingHooks.new
    http = Fizzy::Http.new(config: @config, token_provider: provider, hooks: hooks, faraday: SEAM)
    stub_request(:get, url("/a.json")).to_return(status: 302, headers: { "Location" => "https://evil.example/x" })

    assert_raises(Fizzy::UsageError) { http.get("/a.json", request_options: options) }

    assert_equal [ :start, :end ], hooks.events.map(&:first)
    assert_not_requested(:get, "https://evil.example/x")
  end

  def test_configure_may_change_the_path_within_the_origin
    stub_request(:get, url("/b.json")).to_return(status: 200, body: "{}", headers: JSON_HEADERS)
    stub_request(:get, url("/c.json")).to_return(status: 200, body: "{}", headers: JSON_HEADERS)

    [ "/b.json", "c.json", "https://fizzy.do/b.json", "https://fizzy.do:443/c.json" ].each do |target|
      @http.get("/a.json", request_options: Fizzy::RequestOptions.new(configure: ->(req) { req.path = target }))
    end

    assert_requested(:get, url("/b.json"), times: 2)
    assert_requested(:get, url("/c.json"), times: 2)
  end
  # A relative Link resolves against the URL that answered, which is where
  # configure sent the request, not the URL from before configure. Only the
  # first request is moved, into another directory; the Link is
  # path-relative, so the two bases resolve it differently.
  def moving_first_request
    calls = 0
    Fizzy::RequestOptions.new(configure: lambda { |req|
      calls += 1
      req.path = "/2/archive/boards.json" if calls == 1
    })
  end

  def stub_moved_first_page
    stub_request(:get, url("/2/archive/boards.json"))
      .to_return(status: 200, body: [ BOARD ].to_json,
        headers: JSON_HEADERS.merge("Link" => '<boards.json?page=2>; rel="next"'))
    stub_request(:get, url("/2/archive/boards.json?page=2")).to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)
    stub_request(:get, url("/1/boards.json?page=2")).to_return(status: 200, body: [].to_json, headers: JSON_HEADERS)
  end

  def test_a_walk_resolves_a_relative_link_against_the_url_configure_sent
    stub_moved_first_page

    items = @http.paginate("/1/boards.json", request_options: moving_first_request).to_a

    assert_equal 2, items.size
    assert_requested(:get, url("/2/archive/boards.json?page=2"))
    assert_not_requested(:get, url("/1/boards.json?page=2"))
  end

  def test_a_page_read_resolves_its_continuation_against_the_url_configure_sent
    stub_moved_first_page

    page = @http.read_page("/1/boards.json", request_options: moving_first_request)

    assert_equal url("/2/archive/boards.json?page=2"), page.next
  end

  # The origin is still checked against the URL the SDK asked for: a transport
  # middleware that moved the request to another origin cannot carry the walk
  # there with a relative Link. Its answer is refused before any Link is read,
  # since it came from another origin than the request's.
  class MirrorMiddleware < Faraday::Middleware
    def on_request(env)
      env.url = URI("https://mirror.example/1/boards.json")
    end
  end

  def test_a_relative_link_from_a_foreign_answered_url_is_refused
    http = Fizzy::Http.new(config: @config, token_provider: provider,
      faraday: lambda { |conn|
        conn.use MirrorMiddleware
        conn.adapter RecordingAdapter
      })
    stub_request(:get, "https://mirror.example/1/boards.json")
      .to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS.merge("Link" => '<boards.json?page=2>; rel="next"'))

    error = assert_raises(Fizzy::UsageError) { http.paginate("/1/boards.json").to_a }

    assert_match(%r{\AResponse from https://mirror\.example refused}, error.message)
    assert_raises(Fizzy::UsageError) { http.read_page("/1/boards.json") }
    assert_not_requested(:get, "https://mirror.example/1/boards.json?page=2")
  end
end

# Every generated operation, page siblings included, takes request options and
# hands them to the client's request entry point: each method is called with a
# sentinel and a client that records what reached get/post/.../paginate/read_page.
class FizzyGeneratedRequestOptionsTest < Minitest::Test
  class RecordingClient
    attr_reader :seen, :operations

    def initialize
      @seen = []
      @operations = []
    end

    def hooks = Fizzy::NoopHooks.new

    # A 200 with an empty object: status for the operations that may also
    # answer 204 (x-fizzy-no-content-success), which branch on it.
    Reply = Struct.new(:json, :status)

    %i[get post put patch delete post_raw].each do |verb|
      define_method(verb) do |*_args, operation: nil, request_options: nil, **|
        @seen << request_options
        @operations << operation
        Reply.new({}, 200)
      end
    end

    def paginate(*, operation: nil, request_options: nil, **)
      @seen << request_options
      @operations << operation
      []
    end

    def read_page(*, operation: nil, request_options: nil, **)
      @seen << request_options
      @operations << operation
      nil
    end
  end

  def test_every_generated_operation_forwards_its_request_options
    sentinel = Fizzy::RequestOptions.new(headers: { "X-Sentinel" => "1" })
    services = Fizzy::Services.constants.map { |name| Fizzy::Services.const_get(name) }
      .select { |k| k.is_a?(Class) && k < Fizzy::Services::BaseService }
    methods = services.flat_map { |k| k.public_instance_methods(false).map { |m| [ k, m ] } }

    methods.each do |klass, name|
      parameters = klass.instance_method(name).parameters
      assert_equal [ :key, :request_options ], parameters.last, "#{klass}##{name} takes request_options last"

      client = RecordingClient.new
      args = parameters.filter_map do |type, key|
        [ key, "1" ] if %i[key keyreq].include?(type) && !%i[continuation request_options].include?(key)
      end.to_h
      result = klass.new(client).public_send(name, **args, request_options: sentinel)
      result.to_a if result.is_a?(Enumerator)

      assert_equal [ sentinel ], client.seen.map { |o| o }, "#{klass}##{name} forwards request_options once"
      operation = client.operations.first
      assert_kind_of Fizzy::OperationInfo, operation, "#{klass}##{name} names its operation for an app executor"
      assert_match(/\A[A-Z][A-Za-z]+\z/, operation.operation, "#{klass}##{name} names a canonical operation id")
    end

    # The count the handoff reports: every generated method, siblings included.
    assert_operator methods.size, :>=, 112
  end
end
