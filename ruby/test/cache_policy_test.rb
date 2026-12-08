# frozen_string_literal: true

require_relative "test_helper"
require "webmock"
require "tmpdir"

# The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and Reactive
# Reads") and the ETag store it reads (SPEC §17). Ported from basecamp-sdk's Go
# etag_store_test.go / page_request_options_test.go and its TypeScript
# request-options and executor tests, over Fizzy's boards.
class FizzyCachePolicyTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  BOARD = { "id" => "1", "name" => "B" }.freeze
  BOARDS = "#{BASE}/1/boards.json".freeze
  BOARD_URL = "#{BASE}/1/boards/7".freeze

  # Records every request's start and end.
  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :events

    def initialize
      @events = []
    end

    def on_request_start(info) = @events << [ :start, info.url ]
    def on_request_end(info, result) = @events << [ :end, info.url, result.status_code, result.from_cache ]
  end

  # Records the cache policy each request's options carried, as an app's
  # transport would read it.
  class PolicyMiddleware < Faraday::Middleware
    class << self
      attr_accessor :seen
    end

    def on_request(env)
      options = env.request.context&.[](Fizzy::RequestOptions::CONTEXT_KEY)
      self.class.seen << options&.values&.[](Fizzy::CachePolicy::KEY)
    end
  end

  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
    @sent = []
    sent = @sent
    WebMock.after_request { |signature, _| sent << signature }
    @dir = Dir.mktmpdir("fizzy-cache-policy")
    @config = Fizzy::Config.new(base_url: BASE, max_retries: 3, base_delay: 0.001, max_jitter: 0.0)
  end

  def teardown
    WebMock.reset!
    WebMock::CallbackRegistry.reset
    WebMock.allow_net_connect!
    WebMock.disable!
    FileUtils.rm_rf(@dir)
  end

  def policy(value) = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => value })
  def cache_only = policy(Fizzy::CachePolicy::CACHE_ONLY)
  def network_only = policy(Fizzy::CachePolicy::NETWORK_ONLY)

  def client(token: "t", cache: nil, **kwargs)
    Fizzy::Client.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new(token), cache: cache, **kwargs)
  end

  def store = Fizzy::Cache.new(dir: @dir)

  def header(signature, name)
    signature.headers&.find { |key, _| key.casecmp?(name) }&.last
  end

  def stub_board(etag: '"v1"', body: BOARD)
    stub_request(:get, BOARD_URL).to_return(status: 200, body: body.to_json, headers: JSON_HEADERS.merge("ETag" => etag))
  end

  # -- The key and its values ------------------------------------------------

  def test_the_key_is_the_sdks_own_and_anything_else_is_default
    assert_predicate Fizzy::CachePolicy::KEY, :frozen?
    assert_equal :cache_only, Fizzy::CachePolicy.of(cache_only)
    assert_equal :network_only, Fizzy::CachePolicy.of(network_only)
    [ nil, Fizzy::RequestOptions::EMPTY, policy(:cache_then_network), policy("cache-only"), policy(nil) ].each do |opts|
      assert_equal :default, Fizzy::CachePolicy.of(opts)
    end
  end

  # -- No SDK store: the policy in HTTP's terms -------------------------------

  def test_without_a_store_cache_only_asks_only_if_cached_and_its_504_is_a_miss_sent_once
    stub_request(:get, BOARDS).to_return(status: 504, body: "{}", headers: JSON_HEADERS)

    error = assert_raises(Fizzy::CacheMissError) { client.boards.list(account_id: "1", request_options: cache_only).to_a }

    refute_predicate error, :retryable?
    assert_equal 1, @sent.size
    assert_equal "only-if-cached", header(@sent[0], "Cache-Control")
  end

  def test_without_a_store_network_only_asks_no_cache_on_every_retry_and_page
    stub_request(:get, BOARDS)
      .to_return({ status: 503 }, { status: 200, body: [ BOARD ].to_json,
        headers: JSON_HEADERS.merge("Link" => "<#{BOARDS}?page=2>; rel=\"next\"") })
    stub_request(:get, "#{BOARDS}?page=2").to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)

    assert_equal 2, client.boards.list(account_id: "1", request_options: network_only).to_a.size

    assert_equal 3, @sent.size
    @sent.each { |signature| assert_equal "no-cache", header(signature, "Cache-Control") }
  end

  def test_without_a_store_a_page_read_carries_the_policy_on_its_request
    stub_request(:get, "#{BOARDS}?page=2").to_return(status: 200, body: [ BOARD ].to_json, headers: JSON_HEADERS)

    client.boards.list_page(account_id: "1", continuation: "#{BOARDS}?page=2", request_options: network_only)

    assert_equal "no-cache", header(@sent.last, "Cache-Control")
  end

  def test_a_caller_cache_control_replaces_the_directive_in_any_case
    stub_request(:get, BOARDS).to_return(status: 200, body: "[]", headers: JSON_HEADERS)
    opts = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => :cache_only },
      headers: { "cache-control" => "max-age=0" })

    client.boards.list(account_id: "1", request_options: opts).to_a

    assert_equal "max-age=0", header(@sent[0], "Cache-Control")
  end

  def test_a_write_and_the_default_and_an_unknown_policy_carry_no_directive
    stub_request(:post, BOARDS).to_return(status: 201, body: BOARD.to_json, headers: JSON_HEADERS)
    stub_board

    client.boards.create(account_id: "1", name: "B", request_options: cache_only)
    client.boards.get(account_id: "1", board_id: 7, request_options: policy(Fizzy::CachePolicy::DEFAULT))
    client.boards.get(account_id: "1", board_id: 7, request_options: policy(:stale_ok))

    assert_equal 3, @sent.size
    @sent.each { |signature| assert_nil header(signature, "Cache-Control") }
  end

  def test_the_transport_still_receives_the_key_with_the_options
    PolicyMiddleware.seen = []
    stub_board
    c = client(faraday: ->(conn) { conn.use PolicyMiddleware })

    c.boards.get(account_id: "1", board_id: 7, request_options: network_only)

    assert_equal [ :network_only ], PolicyMiddleware.seen
  end

  # -- Under an app executor ---------------------------------------------------

  def executor_client(replies)
    calls = []
    executor = lambda do |request|
      calls << request
      Fizzy::ExecutorResponse.new(**replies.shift)
    end
    [ Fizzy::Client.new(config: @config, executor: executor), calls ]
  end

  def test_an_executor_gets_the_policy_and_the_directive_on_a_get
    c, calls = executor_client([ { status: 200, headers: JSON_HEADERS, body: "[]" },
      { status: 200, headers: JSON_HEADERS, body: "[]" } ])
    lower = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => :network_only },
      headers: { "cache-control" => "max-age=5" })

    c.boards.list(account_id: "1", request_options: cache_only).to_a
    c.boards.list(account_id: "1", request_options: lower).to_a

    assert_equal :cache_only, Fizzy::CachePolicy.of(calls[0].request_options)
    assert_equal "only-if-cached", calls[0].header("Cache-Control")
    # The caller's header replaces the directive: one value, whatever its case.
    assert_equal [ "max-age=5" ], calls[1].headers.select { |k, _| k.casecmp?("cache-control") }.values
  end

  def test_an_executor_maps_its_only_if_cached_504_to_cache_miss
    c, = executor_client([ { status: 504, headers: JSON_HEADERS, body: "{}" } ])

    assert_raises(Fizzy::CacheMissError) { c.boards.get(account_id: "1", board_id: 7, request_options: cache_only) }
  end

  def test_an_executor_is_handed_default_on_a_write_with_the_other_values_kept
    c, calls = executor_client([ { status: 201, headers: JSON_HEADERS, body: BOARD.to_json } ])
    app_key = Object.new.freeze
    opts = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => :cache_only, app_key => "kept" })

    c.boards.create(account_id: "1", name: "B", request_options: opts)

    assert_equal :default, calls[0].request_options.values[Fizzy::CachePolicy::KEY]
    assert_equal "kept", calls[0].request_options.values[app_key]
    assert_nil calls[0].header("Cache-Control")
  end

  def test_a_client_with_an_executor_refuses_a_store
    assert_raises(Fizzy::UsageError) do
      Fizzy::Client.new(config: @config, executor: ->(_) { }, cache: store)
    end
  end

  # -- With the SDK store --------------------------------------------------------

  def test_default_revalidates_and_a_304_is_answered_from_the_store
    hooks = RecordingHooks.new
    c = client(cache: store, hooks: hooks)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    stub_request(:get, BOARD_URL).with(headers: { "If-None-Match" => '"v1"' }).to_return(status: 304)

    board = c.boards.get(account_id: "1", board_id: 7)

    assert_equal "B", board["name"]
    assert_equal [ :end, BOARD_URL, 200, true ], hooks.events.last
  end

  def test_cache_only_hit_sends_nothing_and_fires_no_hooks
    hooks = RecordingHooks.new
    c = client(cache: store, hooks: hooks)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    before = [ @sent.size, hooks.events.size ]

    board = c.boards.get(account_id: "1", board_id: 7, request_options: cache_only)

    assert_equal "B", board["name"]
    assert_equal before, [ @sent.size, hooks.events.size ]
  end

  def test_cache_only_miss_sends_nothing_and_is_not_retryable
    error = assert_raises(Fizzy::CacheMissError) do
      client(cache: store).boards.get(account_id: "1", board_id: 7, request_options: cache_only)
    end

    refute_predicate error, :retryable?
    assert_empty @sent
  end

  def test_network_only_sends_the_validator_and_no_cache_and_stores_the_answer
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    stub_board(etag: '"v2"', body: BOARD.merge("name" => "C"))

    c.boards.get(account_id: "1", board_id: 7, request_options: network_only)

    assert_equal '"v1"', header(@sent.last, "If-None-Match")
    assert_equal "no-cache", header(@sent.last, "Cache-Control")
    assert_equal "C", c.boards.get(account_id: "1", board_id: 7, request_options: cache_only)["name"]
  end

  def test_network_only_304_confirms_the_stored_entry
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    stub_request(:get, BOARD_URL).to_return(status: 304)

    assert_equal "B", c.boards.get(account_id: "1", board_id: 7, request_options: network_only)["name"]
  end

  def test_the_key_covers_every_credential_so_identities_never_share_an_entry
    shared = store
    stub_board
    client(token: "alice", cache: shared).boards.get(account_id: "1", board_id: 7)
    bob = client(token: "bob", cache: shared)
    cookie = Fizzy::Client.new(config: @config, auth_strategy: Fizzy::CookieAuth.new("alice"), cache: shared)

    [ bob, cookie ].each do |other|
      assert_raises(Fizzy::CacheMissError) do
        other.boards.get(account_id: "1", board_id: 7, request_options: cache_only)
      end
    end
    assert_equal "B", client(token: "alice", cache: shared).boards.get(account_id: "1", board_id: 7,
      request_options: cache_only)["name"]
  end

  def test_a_cookie_identity_is_stored_and_revalidated_under_its_own_cookie
    shared = store
    stub_board
    one = Fizzy::Client.new(config: @config, auth_strategy: Fizzy::CookieAuth.new("s1"), cache: shared)
    one.boards.get(account_id: "1", board_id: 7)
    two = Fizzy::Client.new(config: @config, auth_strategy: Fizzy::CookieAuth.new("s2"), cache: shared)

    two.boards.get(account_id: "1", board_id: 7)

    assert_nil header(@sent.last, "If-None-Match")
  end

  def test_the_store_steps_aside_for_a_caller_header
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    tagged = Fizzy::RequestOptions.new(headers: { "If-None-Match" => '"mine"' })
    stub_request(:get, BOARD_URL).to_return(status: 304)

    response = c.get("/1/boards/7", request_options: tagged)

    assert_equal 304, response.status
    assert_equal '"mine"', header(@sent.last, "If-None-Match")
    stub_board(etag: '"v9"', body: BOARD.merge("name" => "Z"))
    c.get("/1/boards/7", request_options: Fizzy::RequestOptions.new(headers: { "X-Tag" => "t" }))
    # Nothing stored by the call the store stepped aside for.
    assert_equal "B", c.boards.get(account_id: "1", board_id: 7, request_options: cache_only)["name"]
  end

  def test_cache_only_with_a_caller_header_or_configure_is_a_miss_without_sending
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    sent = @sent.size
    [
      { headers: { "X-Tag" => "t" } },
      { configure: ->(_req) { } }
    ].each do |extra|
      opts = Fizzy::RequestOptions.new(values: { Fizzy::CachePolicy::KEY => :cache_only }, **extra)
      assert_raises(Fizzy::CacheMissError) { c.boards.get(account_id: "1", board_id: 7, request_options: opts) }
    end
    assert_equal sent, @sent.size
  end

  def test_configure_steps_the_store_aside
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)

    c.boards.get(account_id: "1", board_id: 7, request_options: Fizzy::RequestOptions.new(configure: ->(_req) { }))

    assert_nil header(@sent.last, "If-None-Match")
  end

  def test_an_entry_is_removed_on_401_403_404_and_410
    [ 401, 403, 404, 410 ].each do |status|
      c = client(cache: store)
      stub_board
      c.boards.get(account_id: "1", board_id: 7)
      stub_request(:get, BOARD_URL).to_return(status: status, body: "{}", headers: JSON_HEADERS)

      assert_raises(Fizzy::Error) { c.boards.get(account_id: "1", board_id: 7) }
      assert_raises(Fizzy::CacheMissError, "after #{status}") do
        c.boards.get(account_id: "1", board_id: 7, request_options: cache_only)
      end
      WebMock.reset!
    end
  end

  def test_a_cache_only_walk_follows_the_stored_links_and_sends_nothing
    c = client(cache: store)
    stub_request(:get, BOARDS).to_return(status: 200, body: [ BOARD ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p1"', "Link" => '</1/boards.json?page=2>; rel="next"'))
    stub_request(:get, "#{BOARDS}?page=2").to_return(status: 200, body: [ BOARD.merge("id" => "2") ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p2"'))
    assert_equal 2, c.boards.list(account_id: "1").to_a.size
    sent = @sent.size

    ids = c.boards.list(account_id: "1", request_options: cache_only).to_a.map { |b| b["id"] }

    assert_equal %w[1 2], ids
    assert_equal sent, @sent.size
  end

  def test_a_cache_only_page_read_answers_from_the_store_with_its_continuation_and_total
    c = client(cache: store)
    stub_request(:get, BOARDS).to_return(status: 200, body: [ BOARD ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p1"', "Link" => "<#{BOARDS}?page=2>; rel=\"next\"",
        "X-Total-Count" => "2"))
    c.boards.list_page(account_id: "1")

    page = c.boards.list_page(account_id: "1", request_options: cache_only)

    assert_equal 1, @sent.size
    assert_equal "#{BOARDS}?page=2", page.next
    assert_equal 2, page.total_count
  end

  def test_a_304_restores_the_entrys_link_and_total_and_its_own_win
    c = client(cache: store)
    stub_request(:get, BOARDS).to_return(status: 200, body: [ BOARD ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p1"', "Link" => "<#{BOARDS}?page=2>; rel=\"next\"",
        "X-Total-Count" => "2"))
    c.boards.list_page(account_id: "1")
    stub_request(:get, BOARDS).to_return(status: 304)

    page = c.boards.list_page(account_id: "1")

    assert_equal "#{BOARDS}?page=2", page.next
    assert_equal 2, page.total_count
    stub_request(:get, BOARDS).to_return(status: 304, headers: { "X-Total-Count" => "3",
      "Link" => "<#{BOARDS}?page=9>; rel=\"next\"" })
    assert_equal [ "#{BOARDS}?page=9", 3 ], c.boards.list_page(account_id: "1").then { |p| [ p.next, p.total_count ] }
    # ...and the merge is stored back.
    assert_equal 3, c.boards.list_page(account_id: "1", request_options: cache_only).total_count
  end

  def test_a_write_with_a_store_is_sent_under_cache_only
    stub_request(:post, BOARDS).to_return(status: 201, body: BOARD.to_json, headers: JSON_HEADERS)

    client(cache: store).boards.create(account_id: "1", name: "B", request_options: cache_only)

    assert_equal 1, @sent.size
    assert_nil header(@sent[0], "Cache-Control")
  end

  def test_an_unknown_policy_with_a_store_revalidates_like_default
    c = client(cache: store)
    stub_board
    c.boards.get(account_id: "1", board_id: 7)

    c.boards.get(account_id: "1", board_id: 7, request_options: policy(99))

    assert_equal '"v1"', header(@sent.last, "If-None-Match")
    assert_nil header(@sent.last, "Cache-Control")
  end
  def test_a_store_that_cannot_be_written_never_fails_the_get
    c = client(cache: store)
    FileUtils.chmod(0o500, @dir)
    stub_board

    assert_equal "B", c.boards.get(account_id: "1", board_id: 7)["name"]
  ensure
    FileUtils.chmod(0o700, @dir)
  end

  def test_a_body_json_cannot_carry_is_not_stored_and_the_get_succeeds
    c = client(cache: store)
    stub_request(:get, BOARD_URL).to_return(status: 200, body: "\xFF\xFE".b,
      headers: { "Content-Type" => "application/octet-stream", "ETag" => '"bin"' })

    assert_equal "\xFF\xFE".b, c.get("/1/boards/7").body.b
    assert_raises(Fizzy::CacheMissError) { c.get("/1/boards/7", request_options: cache_only) }
  end
  # Review round 1 (H4): a header the auth strategy sets is keyed whatever its
  # name, Accept and User-Agent included.
  class AcceptAuth
    include Fizzy::AuthStrategy

    def initialize(accept) = @accept = accept
    def authenticate(headers) = headers.merge!("Authorization" => "Bearer same", "Accept" => @accept)
  end

  def test_an_auth_set_accept_is_part_of_the_key
    shared = store
    stub_board
    Fizzy::Client.new(config: @config, auth_strategy: AcceptAuth.new("application/vnd.a+json"), cache: shared)
      .boards.get(account_id: "1", board_id: 7)
    other = Fizzy::Client.new(config: @config, auth_strategy: AcceptAuth.new("application/vnd.b+json"), cache: shared)

    assert_raises(Fizzy::CacheMissError) { other.boards.get(account_id: "1", board_id: 7, request_options: cache_only) }
    other.boards.get(account_id: "1", board_id: 7)
    assert_nil header(@sent.last, "If-None-Match")
  end

  # Review round 1 (M): a 304 that changes the page's Link while a 403 evicted
  # the entry meanwhile does not write the old snapshot back.
  def test_a_304_merge_does_not_resurrect_an_entry_evicted_meanwhile
    c = client(cache: store)
    stub_request(:get, BOARDS).to_return(status: 200, body: [ BOARD ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p1"', "Link" => "<#{BOARDS}?page=2>; rel=\"next\""))
    c.boards.list_page(account_id: "1")
    nested = false
    stub_request(:get, BOARDS).to_return do
      if nested
        { status: 403, body: "{}", headers: JSON_HEADERS }
      else
        nested = true
        assert_raises(Fizzy::ForbiddenError) { c.boards.list_page(account_id: "1") }
        { status: 304, headers: { "Link" => "<#{BOARDS}?page=9>; rel=\"next\"" } }
      end
    end

    assert_equal "#{BOARDS}?page=9", c.boards.list_page(account_id: "1").next
    assert_raises(Fizzy::CacheMissError) { c.boards.list_page(account_id: "1", request_options: cache_only) }
  end

  # Review round 1 (M): an entry is replaced by rename, so a write that fails
  # partway leaves the old entry whole rather than a partial file.
  def test_a_write_that_fails_partway_leaves_the_old_entry_whole
    cache = store
    cache.store(BOARD_URL, etag: '"v1"', body: "old", identity: { "authorization" => "Bearer t" })
    # The temporary file takes half the entry, then the disk fills.
    original = File.method(:open)
    filled = false
    File.define_singleton_method(:open) do |path, *args, &block|
      if path.to_s.end_with?(".tmp")
        original.call(path, *args) do |file|
          block.call(Object.new.tap do |partial|
            partial.define_singleton_method(:write) do |data|
              file.write(data[0, data.size / 2])
              filled = true
              raise IOError, "disk full"
            end
          end)
        end
      else
        original.call(path, *args, &block)
      end
    end
    begin
      assert_raises(IOError) do
        cache.store(BOARD_URL, etag: '"v2"', body: "new", identity: { "authorization" => "Bearer t" })
      end
    ensure
      File.define_singleton_method(:open, original)
    end

    assert filled, "the store wrote through File.open"
    assert_equal "old", cache.get(BOARD_URL, identity: { "authorization" => "Bearer t" })
    assert_empty Dir.glob(File.join(@dir, "*.tmp"))
  end
  # Review round 2 (M7): clear takes the lock store holds across its compare
  # and rename, so a 304 merge that passed its compare cannot write the old
  # entry back after a clear.
  def test_clear_waits_for_a_compare_and_set_so_nothing_comes_back
    cache = store
    id = { "authorization" => "Bearer t" }
    cache.store(BOARD_URL, etag: '"v1"', body: "old", identity: id)
    snapshot = cache.entry(BOARD_URL, identity: id)
    compared = Queue.new
    proceed = Queue.new
    original = cache.method(:write_entry)
    cache.define_singleton_method(:write_entry) do |*args, **kwargs|
      compared << true
      proceed.pop
      original.call(*args, **kwargs)
    end
    writer = Thread.new { cache.store(BOARD_URL, etag: '"v1"', body: "old", identity: id, link: "<x>", over: snapshot) }
    compared.pop
    clearer = Thread.new { cache.clear }
    sleep 0.05
    proceed << true
    [ writer, clearer ].each(&:join)

    assert_empty Dir.glob(File.join(@dir, "*.json"))
  end
  # Moves the request to another URL below the SDK while on, as an app's
  # redirect-following middleware would (review round 3, M2).
  class FollowRedirect < Faraday::Middleware
    class << self
      attr_accessor :to
    end

    def call(env)
      env.url = URI(self.class.to) if self.class.to
      @app.call(env)
    end
  end

  def test_an_answer_from_another_url_below_the_sdk_is_neither_stored_nor_answers_a_304
    other = "#{BASE}/1/boards/8"
    FollowRedirect.to = nil
    c = client(cache: store, faraday: ->(conn) { conn.use FollowRedirect })
    stub_board
    c.boards.get(account_id: "1", board_id: 7)

    # A 304 from the other URL is not answered with board 7's stored body,
    # and board 7's entry is dropped.
    FollowRedirect.to = other
    stub_request(:get, other).to_return(status: 304)
    refute_equal "B", (c.get("/1/boards/7").body.then { |b| b.empty? ? nil : JSON.parse(b)["name"] })
    FollowRedirect.to = nil
    assert_raises(Fizzy::CacheMissError) { c.boards.get(account_id: "1", board_id: 7, request_options: cache_only) }

    # An ETagged 200 from the other URL is not stored under board 7.
    FollowRedirect.to = other
    stub_request(:get, other).to_return(status: 200, body: BOARD.merge("name" => "Eight").to_json,
      headers: JSON_HEADERS.merge("ETag" => '"v8"'))
    c.boards.get(account_id: "1", board_id: 7)
    FollowRedirect.to = nil
    assert_raises(Fizzy::CacheMissError) { c.boards.get(account_id: "1", board_id: 7, request_options: cache_only) }
  ensure
    FollowRedirect.to = nil
  end
  # A 304 answered from another URL below the SDK is not a revalidation of
  # the requested entry (#settle_stored refuses to answer it from the store),
  # so the hooks must not report it from_cache (basecamp-sdk SPEC §13
  # "Revalidated responses"); the same 304 at the requested URL is.
  def test_a_redirected_304_is_not_reported_from_cache
    hooks = RecordingHooks.new
    FollowRedirect.to = nil
    c = client(cache: store, hooks: hooks, faraday: ->(conn) { conn.use FollowRedirect })
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    stub_request(:get, BOARD_URL).to_return(status: 304)
    c.boards.get(account_id: "1", board_id: 7)

    other = "#{BASE}/1/boards/8"
    FollowRedirect.to = other
    stub_request(:get, other).to_return(status: 304)
    begin
      c.get("/1/boards/7")
    rescue Fizzy::Error
      nil
    end

    ends = hooks.events.select { |event| event.first == :end }
    assert_equal [ false, true, false ], ends.map(&:last)
    assert_equal 304, ends.last[2]
  ensure
    FollowRedirect.to = nil
  end

  # Review round 6 (finding 4): at capacity, a 304 that rewrites an entry's
  # metadata replaces it and evicts nothing.
  def test_revalidating_an_entry_at_capacity_evicts_no_other
    c = client(cache: Fizzy::Cache.new(dir: @dir, max_entries: 2))
    stub_board
    c.boards.get(account_id: "1", board_id: 7)
    stub_request(:get, BOARDS).to_return(status: 200, body: [ BOARD ].to_json,
      headers: JSON_HEADERS.merge("ETag" => '"p1"', "Link" => "<#{BOARDS}?page=2>; rel=\"next\""))
    c.boards.list_page(account_id: "1")
    stub_request(:get, BOARDS).to_return(status: 304, headers: { "Link" => "<#{BOARDS}?page=3>; rel=\"next\"" })

    c.boards.list_page(account_id: "1")

    assert_equal "B", c.boards.get(account_id: "1", board_id: 7, request_options: cache_only)["name"]
    assert_equal "#{BOARDS}?page=3", c.boards.list_page(account_id: "1", request_options: cache_only).next
  end
  # PR #280 bot review (A): the default executor, handed a request whose
  # options carry a policy but whose headers carry no Cache-Control, still
  # sends the directive, so an only-if-cached 504 is answered once; a
  # Cache-Control the request carries wins.
  def test_the_default_executor_sends_the_policys_directive_a_handed_request_lacks
    executor = Fizzy::DefaultExecutor.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    stub_request(:get, BOARDS).to_return(status: 504, body: "{}", headers: JSON_HEADERS)
    request = ->(options, headers = {}) do
      Fizzy::ExecutorRequest.new(method: "GET", url: BOARDS, headers: { "Accept" => "application/json" }.merge(headers),
        idempotent: true, request_options: options)
    end

    assert_equal 504, executor.call(request.(cache_only)).status
    assert_equal 1, @sent.size
    assert_equal "only-if-cached", header(@sent[0], "Cache-Control")

    stub_request(:get, BOARDS).to_return(status: 200, body: "[]", headers: JSON_HEADERS)
    executor.call(request.(network_only))
    assert_equal "no-cache", header(@sent.last, "Cache-Control")
    executor.call(request.(cache_only, { "Cache-Control" => "max-age=0" }))
    assert_equal "max-age=0", header(@sent.last, "Cache-Control")
    stub_request(:post, BOARDS).to_return(status: 201, body: "{}", headers: JSON_HEADERS)
    executor.call(Fizzy::ExecutorRequest.new(method: "POST", url: BOARDS, headers: {}, request_options: cache_only))
    assert_nil header(@sent.last, "Cache-Control")
  end
  # Sets one shared credential String, not a copy, as a strategy rotating its
  # token in place would.
  class SharedTokenAuth
    include Fizzy::AuthStrategy

    def initialize(value) = @value = value
    def authenticate(headers) = headers["Authorization"] = @value
  end

  # PR #280 review: the identity captured for a GET is a copy, so rotating the
  # credential String in place mid-request does not key the old identity's
  # response under the new credential.
  def test_rotating_a_credential_string_in_place_mid_request_keeps_the_old_key
    shared = store
    token = +"Bearer alice"
    rotating = Fizzy::Client.new(config: @config, auth_strategy: SharedTokenAuth.new(token), cache: shared)
    stub_request(:get, BOARD_URL).to_return do
      token.replace("Bearer bob")
      { status: 200, body: BOARD.to_json, headers: JSON_HEADERS.merge("ETag" => '"v1"') }
    end
    rotating.boards.get(account_id: "1", board_id: 7)

    bob = Fizzy::Client.new(config: @config, auth_strategy: SharedTokenAuth.new(+"Bearer bob"), cache: shared)
    alice = Fizzy::Client.new(config: @config, auth_strategy: SharedTokenAuth.new(+"Bearer alice"), cache: shared)
    assert_raises(Fizzy::CacheMissError) { bob.boards.get(account_id: "1", board_id: 7, request_options: cache_only) }
    assert_equal "B", alice.boards.get(account_id: "1", board_id: 7, request_options: cache_only)["name"]
  end
end
