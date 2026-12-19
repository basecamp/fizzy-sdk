# frozen_string_literal: true

require_relative "test_helper"
require "webmock"

# Read-your-writes tokens and Idempotency-Key (README, "Read-your-writes
# tokens" and "Idempotency keys"; ported from basecamp-sdk's Ruby
# write_consistency_test.rb): what the shared fixtures
# (conformance/tests/read_your_writes.json, idempotency_key.json) cannot
# reach, since the harness runs one call at a time on a mock with no clock of
# its own.
class FizzyWriteConsistencyTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  ACCOUNT = "99"
  BOARD = { "id" => "1", "name" => "B" }.freeze
  CARD = { "id" => "2", "number" => 2, "title" => "T" }.freeze
  IDENTITY = { "accounts" => [] }.freeze
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  HONOURED = { "Idempotency-Key-Honored" => "?1" }.freeze
  KEY_FORM = /\A"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"\z/

  # A monotonic clock a test moves by hand.
  class Clock
    attr_accessor :now

    def initialize
      @now = 1000.0
    end

    def call = @now
  end

  # Refreshes once per call, for the 401 replay cases.
  class RefreshingProvider
    include Fizzy::TokenProvider

    def initialize
      @refreshes = 0
    end

    def access_token = "token-#{@refreshes}"
    def refreshable? = true

    def refresh
      @refreshes += 1
      true
    end
  end

  # An executor answering from a script, recording each request it was handed.
  class ScriptedExecutor
    attr_reader :requests

    def initialize(*replies)
      @replies = replies
      @requests = []
    end

    def call(request)
      @requests << request
      @replies.size > 1 ? @replies.shift : @replies.first
    end
  end

  # Stands in for the operation info a generated method passes.
  Operation = Struct.new(:operation)

  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
    @sent = []
    @probes = []
  end

  def teardown
    WebMock.reset!
    WebMock::CallbackRegistry.reset
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def provider = Fizzy::StaticTokenProvider.new("test-token")

  def config(**overrides)
    Fizzy::Config.new(base_url: BASE, timeout: 5, max_retries: 3, base_delay: 0.001, max_jitter: 0.0, **overrides)
  end

  def client(token_provider: provider, **overrides)
    Fizzy::Client.new(config: config(**overrides), token_provider: token_provider)
  end

  def board_url(id = 1) = "#{BASE}/#{ACCOUNT}/boards/#{id}"
  def cards_url = "#{BASE}/#{ACCOUNT}/cards.json"
  def identity_url = "#{BASE}/my/identity.json"

  def update_board(fizzy, id = 1, **kwargs) = fizzy.boards.update(account_id: ACCOUNT, board_id: id, name: "x", **kwargs)
  def get_board(fizzy, id = 1, **kwargs) = fizzy.boards.get(account_id: ACCOUNT, board_id: id, **kwargs)
  def create_card(fizzy, **kwargs) = fizzy.cards.create(account_id: ACCOUNT, title: "x", board_id: "1", **kwargs)

  # Stubs method+url with the replies in turn (the last repeats), recording
  # each request's headers in @sent.
  def stub_replies(method, url, *replies)
    queue = replies.dup
    stub_request(method, url).to_return do |request|
      @sent << request.headers
      reply = queue.size > 1 ? queue.shift : queue.first
      { status: reply.fetch(:status, 200), body: reply.fetch(:body, BOARD).to_json,
        headers: JSON_HEADERS.merge(reply.fetch(:headers, {})) }
    end
  end

  # Answers the probe with a 200, advertising or not, recording its headers
  # in @probes.
  def stub_probe(headers: {})
    stub_request(:get, identity_url).to_return do |request|
      @probes << request.headers
      { status: 200, body: IDENTITY.to_json, headers: JSON_HEADERS.merge(headers) }
    end
  end

  def sent_header(index, name)
    @sent[index]&.find { |key, _| key.casecmp?(name) }&.last
  end

  # A client whose origin a first answer said honours keys.
  def honoured_client(**overrides)
    client(**overrides).tap do |fizzy|
      fizzy.http.idempotency.observe(200, Faraday::Utils::Headers.new.update(HONOURED))
    end
  end

  def refusal_body(code) = { "error" => "Idempotency refusal", "code" => code }

  def executor_reply(status: 200, headers: {}, body: BOARD)
    Fizzy::ExecutorResponse.new(status: status, headers: JSON_HEADERS.merge(headers), body: body.to_json)
  end

  def executor_client(executor) = Fizzy::Client.new(config: config, executor: executor)

  # --- The jar -------------------------------------------------------------

  def test_a_token_expires_fifteen_seconds_after_it_arrived
    clock = Clock.new
    jar = Fizzy::FreshAfterJar.new(clock: clock)
    jar.capture("v1.a")
    clock.now += 14.999

    assert_equal [ "v1.a" ], jar.tokens
    clock.now += 0.001

    assert_empty jar.tokens
    assert_nil jar.outgoing
  end

  def test_an_expired_token_is_not_sent_on_a_read
    clock = Clock.new
    fizzy = client
    fizzy.http.instance_variable_set(:@fresh_after, Fizzy::FreshAfterJar.new(clock: clock))
    stub_replies(:patch, board_url, { headers: { "Fresh-After" => "v1.a" } })
    stub_replies(:get, board_url, {})
    update_board(fizzy)
    get_board(fizzy)
    clock.now += 15
    get_board(fizzy)

    assert_equal "v1.a", sent_header(1, "Fresh-After")
    assert_equal "no-cache", sent_header(1, "Cache-Control")
    assert_nil sent_header(2, "Fresh-After")
    assert_nil sent_header(2, "Cache-Control")
  end

  def test_serial_writes_keep_both_tokens_and_overlapping_ones_answered_in_reverse_keep_both
    jar = Fizzy::FreshAfterJar.new
    jar.capture("v1.a")
    jar.capture("v1.b")

    assert_equal %w[v1.a v1.b], jar.tokens, "a newer token replaces no older one"

    jar.clear
    # Two writes built before either answered, answered b then a.
    jar.capture("v1.b")
    jar.capture("v1.a")

    assert_equal %w[v1.b v1.a], jar.tokens
  end

  def test_two_concurrent_writes_answered_in_reverse_order_keep_both_tokens
    fizzy = client
    first_arrived = Queue.new
    second_answered = Queue.new
    stub_request(:patch, board_url(1)).to_return do
      first_arrived << true
      second_answered.pop # answered after the other write
      { status: 200, body: BOARD.to_json, headers: JSON_HEADERS.merge("Fresh-After" => "v1.first") }
    end
    stub_request(:patch, board_url(2)).to_return do
      { status: 200, body: BOARD.to_json, headers: JSON_HEADERS.merge("Fresh-After" => "v1.second") }
    end
    stub_replies(:get, board_url(3), {})

    first = Thread.new { update_board(fizzy, 1) }
    first_arrived.pop # the first write is built and on the wire before the second starts
    update_board(fizzy, 2)
    second_answered << true
    first.join
    get_board(fizzy, 3)

    assert_equal %w[v1.second v1.first], fizzy.fresh_after.tokens
    assert_equal "v1.second, v1.first", sent_header(0, "Fresh-After")
  end

  def test_many_threads_capturing_at_once_leave_a_consistent_jar
    jar = Fizzy::FreshAfterJar.new
    threads = 8.times.map do |thread|
      Thread.new do
        50.times do |i|
          jar.capture("v1.t#{thread}-#{i}")
          jar.outgoing
          jar.absorb("v1.t#{thread}-#{i - 1}") if i.positive?
        end
      end
    end
    threads.each(&:join)

    assert_operator jar.tokens.size, :<=, Fizzy::FreshAfterJar::MAX_TOKENS
    assert_equal jar.tokens.uniq, jar.tokens
  end

  def test_the_jar_holds_four_entries
    jar = Fizzy::FreshAfterJar.new
    %w[a b c d e].each { |token| jar.capture("v1.#{token}") }

    assert_equal %w[v1.b v1.c v1.d v1.e], jar.tokens
  end

  def test_a_header_over_2048_bytes_leaves_off_the_oldest_tokens
    jar = Fizzy::FreshAfterJar.new
    tokens = %w[a b c d].map { |letter| letter * 512 }
    tokens.each { |token| jar.capture(token) }
    value = jar.outgoing

    assert_equal tokens.drop(1).join(", "), value, "four 512-byte tokens joined are 2,054 bytes"
    assert_operator value.bytesize, :<=, Fizzy::FreshAfterJar::MAX_HEADER_BYTES
    assert_equal tokens, jar.tokens, "the jar keeps them; only the header leaves them off"
  end

  def test_absorb_tokens_and_clear
    jar = client.fresh_after
    jar.absorb("v1.from-elsewhere")
    jar.absorb("v1.other")

    assert_equal %w[v1.from-elsewhere v1.other], jar.tokens, "a newer absorbed token replaces no older one"
    jar.clear

    assert_empty jar.tokens
  end

  def test_the_jar_keeps_frozen_copies_of_its_tokens
    jar = client.fresh_after
    given = +"v1.mine"
    jar.absorb(given)
    given << "!bad"
    jar.capture(+"v1.captured")

    assert_equal %w[v1.mine v1.captured], jar.tokens, "a caller's String changed after absorb changes no entry"
    assert(jar.tokens.all?(&:frozen?), "a returned token cannot be changed in place")
    assert_equal "v1.mine", jar.outgoing.split(", ").first
  end

  # An app executor's answer it reports from another origin (a redirect it
  # followed) is neither captured, read for support, nor judged fresh.
  def test_an_executor_answer_from_another_origin_is_not_read_or_judged
    foreign = Fizzy::ExecutorResponse.new(status: 200, body: BOARD.to_json, url: "https://elsewhere.example/1/boards/1",
      headers: JSON_HEADERS.merge("Fresh-After" => "v1.foreign", "Freshness" => "fresh", "Idempotency-Key-Honored" => "?1"))
    fizzy = executor_client(ScriptedExecutor.new(foreign))

    error = assert_raises(Fizzy::NotConfirmedError) do
      get_board(fizzy, request_options: Fizzy::RequestOptions.new(freshness: :require))
    end
    assert_equal "unknown", error.freshness
    assert_empty fizzy.fresh_after.tokens
    refute_predicate fizzy.http.instance_variable_get(:@idempotency), :honoured?

    here = Fizzy::ExecutorResponse.new(status: 200, body: BOARD.to_json, url: board_url,
      headers: JSON_HEADERS.merge("Fresh-After" => "v1.here", "Freshness" => "fresh"))
    control = executor_client(ScriptedExecutor.new(here))
    get_board(control, request_options: Fizzy::RequestOptions.new(freshness: :require))

    assert_equal %w[v1.here], control.fresh_after.tokens, "the control: the API origin's answer is read"
  end

  def test_absorb_refuses_a_value_outside_the_token_grammar
    jar = Fizzy::FreshAfterJar.new
    [ "", "a b", "v1.a, v1.b", "a;q=1", "x" * 513, nil, 42 ].each do |value|
      error = assert_raises(Fizzy::UsageError) { jar.absorb(value) }
      assert_equal "usage", error.code
    end
    jar.absorb("x" * 512)

    assert_equal 1, jar.tokens.size
  end

  def test_a_value_outside_the_grammar_is_not_captured
    jar = Fizzy::FreshAfterJar.new
    [ nil, "", "v1.a, v1.b", "x" * 513, "a b" ].each { |value| jar.capture(value) }

    assert_empty jar.tokens
  end

  # --- Attach and capture --------------------------------------------------

  def test_a_cache_only_read_sends_and_captures_nothing
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    stub_replies(:get, board_url, { headers: { "Fresh-After" => "v1.from-cache-only" } })
    cache_only = Fizzy::RequestOptions.new(headers: { "Cache-Control" => "only-if-cached" })
    get_board(fizzy, request_options: cache_only)

    assert_nil sent_header(0, "Fresh-After")
    assert_equal "only-if-cached", sent_header(0, "Cache-Control")
    assert_equal [ "v1.held" ], fizzy.fresh_after.tokens
  end

  # README, "Capture": an answer from another origin is neither captured,
  # judged, nor read for support.
  def test_a_response_from_another_origin_is_not_read
    http = client.http
    http.fresh_after.absorb("v1.held")
    read = http.send(:begin_call, :get, "https://elsewhere.example/1/boards/1")
    http.send(:settle, read, { "Fresh-After" => "v1.foreign", "Freshness" => "invalid" }, 200)

    assert_empty read.headers, "tokens go only to the API origin"
    assert_equal [ "v1.held" ], http.fresh_after.tokens
    create = Operation.new("CreateCard")
    call = http.send(:begin_call, :post, "https://elsewhere.example/1/cards.json", operation: create)
    http.send(:settle, call, HONOURED, 201)

    refute_nil call.key
    assert_equal :unknown, http.idempotency.state
    on_origin = http.send(:begin_call, :post, cards_url, operation: create)
    http.send(:settle, on_origin, HONOURED, 201)

    assert_equal :honoured, http.idempotency.state, "the control: the same answer on the API origin advertises"
  end

  def test_an_error_response_is_captured_too
    fizzy = client
    stub_replies(:patch, board_url, { status: 422, body: { "error" => "bad" }, headers: { "Fresh-After" => "v1.err" } })

    assert_raises(Fizzy::ValidationError) { update_board(fizzy) }
    assert_equal [ "v1.err" ], fizzy.fresh_after.tokens
  end

  def test_a_caller_header_replaces_the_sdks
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    stub_replies(:get, board_url, {})
    options = Fizzy::RequestOptions.new(headers: { "cache-control" => "max-age=0", "fresh-after" => "v1.mine" })
    get_board(fizzy, request_options: options)

    assert_equal "v1.mine", sent_header(0, "Fresh-After")
    assert_equal "max-age=0", sent_header(0, "Cache-Control")
  end

  def test_omit_sends_no_token
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    stub_replies(:get, board_url, {})
    get_board(fizzy, request_options: Fizzy::RequestOptions.new(freshness: :omit))

    assert_nil sent_header(0, "Fresh-After")
    assert_nil sent_header(0, "Cache-Control")
  end

  def test_freshness_invalid_drops_nothing
    fizzy = client
    fizzy.fresh_after.absorb("v1.carried")
    stub_replies(:get, board_url, { headers: { "Freshness" => "invalid", "Fresh-After" => "v1.new" } }, {})
    get_board(fizzy)
    get_board(fizzy)

    assert_equal %w[v1.carried v1.new], fizzy.fresh_after.tokens
    assert_equal "v1.carried, v1.new", sent_header(1, "Fresh-After"), "the next read still carries it"
  end

  def test_require_counts_freshness_invalid_as_unknown
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    stub_replies(:get, board_url, { headers: { "Freshness" => "invalid" } })
    error = assert_raises(Fizzy::NotConfirmedError) do
      get_board(fizzy, request_options: Fizzy::RequestOptions.new(freshness: :require))
    end

    assert_equal "unknown", error.freshness
  end

  def test_require_fails_a_walk_on_the_first_page_not_fresh
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    list = "#{BASE}/#{ACCOUNT}/boards.json"
    stub_request(:get, list).to_return do |request|
      @sent << request.headers
      { status: 200, body: [ BOARD ].to_json,
        headers: JSON_HEADERS.merge("Freshness" => "fresh", "Link" => "<#{list}?page=2>; rel=\"next\"") }
    end
    stub_request(:get, "#{list}?page=2").to_return do |request|
      @sent << request.headers
      { status: 200, body: [ BOARD ].to_json,
        headers: JSON_HEADERS.merge("Freshness" => "stale", "Link" => "<#{list}?page=3>; rel=\"next\"") }
    end
    page3 = stub_request(:get, "#{list}?page=3").to_return(status: 200, body: "[]")
    require_fresh = Fizzy::RequestOptions.new(freshness: :require)

    error = assert_raises(Fizzy::NotConfirmedError) do
      fizzy.boards.list(account_id: ACCOUNT, request_options: require_fresh).to_a
    end
    assert_equal "stale", error.freshness
    assert_equal 200, error.http_status
    assert_equal "not_confirmed", error.code
    refute_predicate error, :retryable?
    assert_equal 2, @sent.size
    assert(@sent.all? { |headers| headers["Fresh-After"] == "v1.held" }, "every page carries the token")
    assert_not_requested page3
  end

  def test_require_fails_a_cache_only_read
    fizzy = client
    stub_replies(:get, board_url, { headers: { "Freshness" => "fresh" } })
    options = Fizzy::RequestOptions.new(headers: { "Cache-Control" => "only-if-cached" }, freshness: :require)
    error = assert_raises(Fizzy::NotConfirmedError) { get_board(fizzy, request_options: options) }

    assert_equal "unknown", error.freshness
  end

  def test_require_counts_an_answer_from_another_origin_as_unknown
    http = client.http
    options = Fizzy::RequestOptions.new(freshness: :require)
    response = Fizzy::Response.new(body: "{}", status: 200, headers: { "Freshness" => "fresh" })
    foreign = http.send(:begin_call, :get, "https://elsewhere.example/1/boards/1", request_options: options)
    error = assert_raises(Fizzy::NotConfirmedError) { http.send(:require_fresh!, foreign, response) }

    assert_equal "unknown", error.freshness
    on_origin = http.send(:begin_call, :get, board_url, request_options: options)

    assert_same response, http.send(:require_fresh!, on_origin, response), "the control: fresh on the API origin passes"
  end

  def test_require_is_ignored_on_a_write
    fizzy = client
    stub_replies(:patch, board_url, {})
    update_board(fizzy, request_options: Fizzy::RequestOptions.new(freshness: :require))

    assert_equal 1, @sent.size
  end

  def test_an_unknown_freshness_is_the_default
    assert_equal :automatic, Fizzy::RequestOptions.new(freshness: :bogus).freshness
    assert_predicate Fizzy::RequestOptions.new(freshness: :automatic), :empty?
    refute_predicate Fizzy::RequestOptions.new(freshness: :omit), :empty?
  end

  # --- Inertness ------------------------------------------------------------

  # Against a server that sends none of these headers (today's Fizzy), the
  # only additions are the key on a keyed create and, after a create's lost
  # response, one GetMyIdentity probe: no read carries Fresh-After or
  # Cache-Control, no other write a key, and nothing is resent.
  def test_a_server_sending_none_of_the_headers_sees_only_the_key_and_one_probe
    fizzy = client
    stub_replies(:get, board_url, {})
    stub_replies(:patch, board_url, {})
    stub_replies(:post, cards_url, { status: 201, body: CARD })
    stub_replies(:post, "#{BASE}/#{ACCOUNT}/cards/2/closure.json", { status: 204, body: nil })
    get_board(fizzy)
    update_board(fizzy)
    create_card(fizzy)
    get_board(fizzy)
    fizzy.cards.close(account_id: ACCOUNT, card_number: 2)

    added = @sent.map { |headers| headers.keys.grep(/\A(fresh-after|cache-control|idempotency-key)\z/i) }

    assert_equal [ [], [], [ "Idempotency-Key" ], [], [] ], added
    assert_empty fizzy.fresh_after.tokens
    assert_equal :not_honoured, fizzy.http.idempotency.state, "a 2xx without the header"

    WebMock.reset!
    @sent.clear
    lost = client
    stub_probe
    stub_request(:post, cards_url).to_raise(Errno::ECONNRESET)

    assert_raises(Fizzy::NetworkError) { create_card(lost) }
    assert_requested :post, cards_url, times: 1
    assert_equal 1, @probes.size, "one probe, and no resend once it says nothing"
    assert_equal :not_honoured, lost.http.idempotency.state
  end

  # --- Idempotency keys ----------------------------------------------------

  def test_a_minted_key_is_a_uuidv7_of_its_mint_time
    random = Object.new
    def random.bytes(count) = "\xFF".b * count

    key = Fizzy::Idempotency.mint(now: Time.at(Rational(1_721_000_000_123, 1000)), random: random)

    # 1_721_000_000_123 ms is 0x0190_b397_fa7b; version 7, variant 10, and
    # the random bits all ones.
    assert_equal %("0190b397-fa7b-7fff-bfff-ffffffffffff"), key
    zero = Object.new
    def zero.bytes(count) = "\x00".b * count

    assert_equal %("00000000-0000-7000-8000-000000000000"), Fizzy::Idempotency.mint(now: Time.at(0), random: zero)
    assert_match KEY_FORM, Fizzy::Idempotency.mint
  end

  def test_a_create_carries_the_key_minted_at_its_first_send
    fizzy = client
    fizzy.http.idempotency_clock = -> { Time.at(Rational(1_721_000_000_123, 1000)) }
    stub_replies(:post, cards_url, { status: 201, body: CARD })
    create_card(fizzy)

    key = sent_header(0, "Idempotency-Key")

    assert_match KEY_FORM, key
    assert_equal 1_721_000_000_123, key.delete('"-')[0, 12].to_i(16), "the first 48 bits are the mint time in ms"
  end

  def test_each_call_mints_its_own_key
    fizzy = client
    stub_replies(:post, cards_url, { status: 201, body: CARD })
    3.times { create_card(fizzy) }

    assert_equal 3, @sent.map { |headers| headers["Idempotency-Key"] }.uniq.size
  end

  def test_the_key_is_minted_once_across_a_401_replay
    fizzy = client(token_provider: RefreshingProvider.new, max_retries: 1)
    stub_replies(:post, cards_url, { status: 401, body: {} }, { status: 201, body: CARD })
    create_card(fizzy)

    assert_equal 2, @sent.size, "the replay is the mutation path's, uncounted, at a budget of one"
    assert_match KEY_FORM, sent_header(0, "Idempotency-Key")
    assert_equal sent_header(0, "Idempotency-Key"), sent_header(1, "Idempotency-Key")
  end

  def test_the_key_is_one_across_retries_and_a_401_replay_on_an_honoured_origin
    fizzy = honoured_client(token_provider: RefreshingProvider.new, max_retries: 3)
    stub_replies(:post, cards_url, { status: 503, body: {} }, { status: 401, body: {} }, { status: 503, body: {} },
      { status: 201, body: CARD })
    create_card(fizzy)

    assert_equal 4, @sent.size
    assert_equal 1, @sent.map { |headers| headers["Idempotency-Key"] }.uniq.size
  end

  def test_an_honoured_create_retries_under_its_block_capped_by_max_retries
    fizzy = honoured_client(max_retries: 5)
    stub_replies(:post, cards_url, { status: 503, body: {} })

    error = assert_raises(Fizzy::APIError) { create_card(fizzy) }
    assert_equal 3, @sent.size, "the operation's block allows three attempts"
    assert_equal sent_header(0, "Idempotency-Key"), error.idempotency_key

    WebMock.reset!
    @sent.clear
    stub_replies(:post, cards_url, { status: 500, body: {} })

    assert_raises(Fizzy::APIError) { create_card(fizzy) }
    assert_equal 1, @sent.size, "a 500 is not in the block's retry_on"
  end

  def test_a_create_whose_block_allows_one_attempt_is_never_retried
    fizzy = honoured_client
    url = "#{BASE}/session.json"
    stub_replies(:post, url, { status: 503, body: {} })

    assert_raises(Fizzy::APIError) { fizzy.sessions.create(email_address: "a@example.com") }
    assert_equal 1, @sent.size
    assert_match KEY_FORM, sent_header(0, "Idempotency-Key")
  end

  def test_a_callers_key_is_sent_exactly_as_given
    fizzy = client
    stub_replies(:post, cards_url, { status: 201, body: CARD })
    [ "8c1f2a4e-0000-4000-8000-000000000001", %("quoted"), "x" * 257 ].each do |key|
      create_card(fizzy, request_options: Fizzy::RequestOptions.new(headers: { "idempotency-key" => key }))
    end

    assert_equal [ "8c1f2a4e-0000-4000-8000-000000000001", %("quoted"), "x" * 257 ],
      @sent.map { |headers| headers["Idempotency-Key"] }
  end

  def test_a_callers_key_no_header_can_carry_is_refused_before_sending
    [ "", "x" * 258, "café", "a\tb", "a\x7Fb" ].each do |key|
      error = assert_raises(Fizzy::UsageError) do
        Fizzy::RequestOptions.new(headers: { "Idempotency-Key" => key })
      end
      assert_equal "usage", error.code
    end
  end

  def test_support_is_set_by_the_header_at_any_status_and_withdrawn_by_a_2xx_without_it
    support = Fizzy::Idempotency::Support.new
    headers = ->(hash) { Faraday::Utils::Headers.new.update(hash) }

    assert_predicate support, :unknown?
    support.observe(404, headers.({}))
    support.observe(500, headers.({}))

    assert_predicate support, :unknown?, "an error without the header says nothing"
    support.observe(409, headers.(HONOURED))

    assert_predicate support, :honoured?
    support.observe(304, headers.({}))
    support.observe(200, headers.({}), revalidated: true)

    assert_predicate support, :honoured?, "a 304, and a 2xx a cache made of one, never withdraw"
    support.observe(201, headers.({ "Idempotency-Key-Honored" => "?0" }))

    assert_equal :not_honoured, support.state
    support.observe(304, headers.(HONOURED))

    assert_predicate support, :honoured?, "a 304 carrying the header advertises"
  end

  def test_support_learned_from_a_read_applies_to_a_later_create
    fizzy = client
    stub_replies(:get, board_url, { status: 200, headers: HONOURED })
    stub_replies(:post, cards_url, { status: 503, body: {} }, { status: 201, body: CARD })
    get_board(fizzy)
    create_card(fizzy)

    assert_equal 3, @sent.size, "the create retried its 503"
    assert_equal sent_header(1, "Idempotency-Key"), sent_header(2, "Idempotency-Key")
    refute_same fizzy.http.idempotency, client.http.idempotency, "each client knows its own origin"
  end

  def test_a_create_on_an_unknown_origin_is_sent_once_and_a_5xx_sends_no_probe
    [ 500, 502, 503, 504 ].each do |status|
      WebMock.reset!
      @sent.clear
      @probes.clear
      fizzy = client
      stub_probe(headers: HONOURED)
      stub_replies(:post, cards_url, { status: status, body: {} })

      error = assert_raises(Fizzy::APIError, status.to_s) { create_card(fizzy) }
      assert_equal 1, @sent.size, status
      assert_empty @probes, "a #{status} is an answer, not a lost response"
      assert_equal sent_header(0, "Idempotency-Key"), error.idempotency_key
    end
  end

  def test_a_lost_response_probes_once_with_no_fresh_after_key_or_capture
    fizzy = client
    fizzy.fresh_after.absorb("v1.held")
    stub_probe(headers: { "Fresh-After" => "v1.probe" })
    stub_request(:post, cards_url).to_raise(Errno::ECONNRESET)
    options = Fizzy::RequestOptions.new(headers: { "X-Mine" => "1" })

    error = assert_raises(Fizzy::NetworkError) { create_card(fizzy, request_options: options) }
    assert_equal 1, @probes.size
    probe = @probes.first

    assert_nil probe["Fresh-After"]
    assert_nil probe["Idempotency-Key"]
    assert_nil probe["X-Mine"], "none of the call's request options"
    assert_equal [ "v1.held" ], fizzy.fresh_after.tokens, "the probe captures nothing but support"
    assert_equal :not_honoured, fizzy.http.idempotency.state
    assert_match KEY_FORM, error.idempotency_key
    refute_predicate error, :retryable?, "a lost create is not safe to resend blind"
  end

  def test_a_probe_that_advertises_resends_the_create_under_its_key
    fizzy = client
    stub_probe(headers: HONOURED)
    keys = []
    stub_request(:post, cards_url).to_return do |request|
      keys << request.headers["Idempotency-Key"]
      raise Errno::ECONNRESET if keys.size == 1

      { status: 201, body: CARD.to_json, headers: JSON_HEADERS }
    end
    create_card(fizzy)

    assert_equal 1, @probes.size
    assert_equal 2, keys.size
    assert_match KEY_FORM, keys.first
    assert_equal keys.first, keys.last
  end

  def test_no_probe_when_the_request_never_left_or_support_is_known
    fizzy = client
    stub_probe
    stub_request(:post, cards_url).to_raise(Errno::ECONNREFUSED)

    assert_raises(Fizzy::NetworkError) { create_card(fizzy) }
    assert_empty @probes, "a refused connection sent nothing"

    known = client
    known.http.idempotency.observe(200, Faraday::Utils::Headers.new)
    stub_request(:post, cards_url).to_raise(Errno::ECONNRESET)

    assert_raises(Fizzy::NetworkError) { create_card(known) }
    assert_empty @probes, "support is known: not honoured"
  end

  def test_no_probe_when_the_call_could_not_resend
    stub_probe(headers: HONOURED)
    stub_request(:post, cards_url).to_raise(Errno::ECONNRESET)
    fizzy = client(max_retries: 1)

    error = assert_raises(Fizzy::NetworkError) { create_card(fizzy) }
    assert_empty @probes, "one attempt allowed: a probe could lead to no resend"
    assert_predicate fizzy.http.idempotency, :unknown?
    assert_match KEY_FORM, error.idempotency_key
    refute_predicate error, :retryable?
  end

  # The session operations declare one attempt: a probe could lead to no
  # resend, so a sign-in's lost response sends none.
  def test_a_session_operations_lost_response_sends_no_probe
    fizzy = client
    stub_probe(headers: HONOURED)
    stub_request(:post, "#{BASE}/session.json").to_raise(Errno::ECONNRESET)

    error = assert_raises(Fizzy::NetworkError) { fizzy.sessions.create(email_address: "a@example.com") }
    assert_empty @probes
    assert_requested :post, "#{BASE}/session.json", times: 1
    assert_match KEY_FORM, error.idempotency_key
    assert_predicate fizzy.http.idempotency, :unknown?
  end

  def test_a_probe_that_fails_leaves_the_creates_own_error
    fizzy = client
    stub_request(:get, identity_url).to_raise(Errno::ECONNRESET)
    stub_request(:post, cards_url).to_raise(Errno::ECONNRESET)

    error = assert_raises(Fizzy::NetworkError) { create_card(fizzy) }
    assert_match KEY_FORM, error.idempotency_key
    assert_requested :get, identity_url, times: 1
    assert_requested :post, cards_url, times: 1
    assert_predicate fizzy.http.idempotency, :unknown?
  end

  def test_an_honoured_origin_retries_a_409_in_progress_and_not_a_plain_409
    fizzy = honoured_client
    stub_replies(:post, cards_url,
      { status: 409, body: refusal_body("idempotency_in_progress"), headers: HONOURED.merge("Retry-After" => "0") },
      { status: 201, body: CARD })
    create_card(fizzy)

    assert_equal 2, @sent.size
    @sent.clear
    WebMock.reset!
    stub_replies(:post, cards_url, { status: 409, body: { "error" => "Conflict" } }, { status: 201, body: CARD })

    error = assert_raises(Fizzy::APIError) { create_card(fizzy) }
    assert_equal 1, @sent.size
    assert_equal 409, error.http_status
  end

  def test_each_outcome_unknown_refusal_is_its_own_error_with_the_key
    { 409 => %w[idempotency_outcome_unknown idempotency_unreplayable], 410 => %w[idempotency_key_expired] }
      .each do |status, codes|
      codes.each do |code|
        WebMock.reset!
        @sent.clear
        fizzy = honoured_client
        stub_replies(:post, cards_url, { status: status, body: refusal_body(code),
          headers: HONOURED.merge("X-Request-Id" => "req-1") })

        error = assert_raises(Fizzy::OutcomeUnknownError, code) { create_card(fizzy) }
        assert_equal 1, @sent.size, code
        assert_equal "outcome_unknown", error.code
        assert_equal status, error.http_status
        assert_equal sent_header(0, "Idempotency-Key"), error.idempotency_key
        assert_equal "req-1", error.request_id
        refute_predicate error, :retryable?
        assert_equal 7, error.exit_code
        assert_kind_of Fizzy::APIError, error, "a handler for API errors still catches it"
      end
    end
  end

  def test_a_refused_minted_key_is_resent_once_without_it_and_a_callers_is_not
    fizzy = client
    stub_replies(:post, cards_url, { status: 400, body: refusal_body("idempotency_unsupported"), headers: HONOURED })

    error = assert_raises(Fizzy::ValidationError) { create_card(fizzy) }
    assert_equal 2, @sent.size, "resent once, and the resend is never itself resent or retried"
    assert_match KEY_FORM, sent_header(0, "Idempotency-Key")
    assert_nil sent_header(1, "Idempotency-Key")
    assert_nil error.idempotency_key, "the resend sent no key"

    @sent.clear
    options = Fizzy::RequestOptions.new(headers: { "Idempotency-Key" => "k-1" })

    error = assert_raises(Fizzy::ValidationError) { create_card(fizzy, request_options: options) }
    assert_equal 1, @sent.size
    assert_equal "k-1", error.idempotency_key
  end

  def test_the_key_rides_every_error_of_a_keyed_create_and_no_other
    fizzy = client
    stub_replies(:post, cards_url, { status: 422, body: { "error" => "bad" } })
    stub_replies(:patch, board_url, { status: 422, body: { "error" => "bad" } })

    create = assert_raises(Fizzy::ValidationError) { create_card(fizzy) }
    update = assert_raises(Fizzy::ValidationError) { update_board(fizzy) }
    assert_equal "validation", create.code
    assert_equal sent_header(0, "Idempotency-Key"), create.idempotency_key
    assert_nil update.idempotency_key
  end

  # An operation declared idempotent (CloseCard) is no keyed create: it
  # retries under its own declaration, as before, and carries no key.
  def test_an_idempotent_post_carries_no_key_and_retries_as_declared
    fizzy = honoured_client
    stub_replies(:post, "#{BASE}/#{ACCOUNT}/cards/2/closure.json", { status: 503, body: {} })

    error = assert_raises(Fizzy::APIError) { fizzy.cards.close(account_id: ACCOUNT, card_number: 2) }
    assert_equal 3, @sent.size
    assert(@sent.none? { |headers| headers.key?("Idempotency-Key") })
    assert_nil error.idempotency_key
  end

  # --- Generated table ------------------------------------------------------

  def test_the_keyed_table_lists_the_creates_and_none_of_the_idempotent_posts
    blocks = Fizzy::KeyedOperations::BLOCKS

    assert_predicate blocks, :frozen?
    assert_equal 29, blocks.size
    assert_equal({ max_attempts: 3, retry_on: [ 429, 503 ], base_delay_ms: 1000, backoff: "exponential" },
      blocks["CreateCard"])
    assert_equal 1, blocks["CreateSession"][:max_attempts]
    refute blocks.key?("CloseCard")
    refute blocks.key?("UpdateBoard")
  end

  def test_a_retry_policy_built_from_a_block_takes_the_lower_cap_and_the_blocks_statuses
    policy = Fizzy::RetryPolicy.for(retried: true, cap: 5, base_delay: 0.5,
      block: Fizzy::KeyedOperations::BLOCKS["CreateCard"])

    assert_equal 3, policy.max_attempts
    assert_equal [ 429, 503 ], policy.retry_on
    assert_equal 2, Fizzy::RetryPolicy.for(retried: true, cap: 2, base_delay: 0.5,
      block: Fizzy::KeyedOperations::BLOCKS["CreateCard"]).max_attempts
  end

  # --- Through an app executor ---------------------------------------------

  def test_an_app_executor_carries_tokens_and_returns_them
    executor = ScriptedExecutor.new(executor_reply(headers: { "fresh-after" => "v1.app" }), executor_reply)
    fizzy = executor_client(executor)
    update_board(fizzy)
    get_board(fizzy, request_options: Fizzy::RequestOptions.new(headers: { "cache-control" => "max-age=5" }))
    write, read = executor.requests

    assert_nil write.header("Fresh-After")
    assert_equal "v1.app", read.header("Fresh-After")
    assert_equal [ "max-age=5" ], read.headers.select { |name, _| name.casecmp?("Cache-Control") }.values,
      "the caller's Cache-Control replaces the SDK's, not beside it"
  end

  def test_an_app_executor_error_reply_is_captured
    executor = ScriptedExecutor.new(executor_reply(status: 500, headers: { "Fresh-After" => "v1.err" }, body: {}))
    fizzy = executor_client(executor)

    assert_raises(Fizzy::APIError) { update_board(fizzy) }
    assert_equal [ "v1.err" ], fizzy.fresh_after.tokens
  end

  def test_an_app_executor_sees_a_create_built_on_an_honoured_origin_as_idempotent_with_its_policy
    executor = ScriptedExecutor.new(executor_reply(status: 201, body: CARD, headers: HONOURED))
    fizzy = executor_client(executor)
    2.times { create_card(fizzy) }
    unknown, honoured = executor.requests

    refute unknown.idempotent
    assert_equal 1, unknown.retry_policy.max_attempts
    assert honoured.idempotent
    assert_equal 3, honoured.retry_policy.max_attempts
    assert_equal [ 429, 503 ], honoured.retry_policy.retry_on
    assert_match KEY_FORM, honoured.header("Idempotency-Key")
  end

  def test_an_app_executor_never_probes_and_its_errors_carry_the_key
    executor = ScriptedExecutor.new(executor_reply(status: 500, body: {}))
    fizzy = executor_client(executor)

    error = assert_raises(Fizzy::APIError) { create_card(fizzy) }
    assert_equal 1, executor.requests.size, "no probe: an app executor's retries are its own"
    assert_equal executor.requests.first.header("Idempotency-Key"), error.idempotency_key
    assert_predicate fizzy.http.idempotency, :unknown?
  end

  def test_an_app_executors_network_error_on_a_create_is_not_retryable
    fizzy = executor_client(->(_request) { raise Fizzy::Executor::Timeout, "gave up" })

    error = assert_raises(Fizzy::NetworkError) { create_card(fizzy) }
    assert_match KEY_FORM, error.idempotency_key
    refute_predicate error, :retryable?, "a blind resend duplicates on a server that doesn't honour keys"

    read = assert_raises(Fizzy::NetworkError) { get_board(fizzy) }
    assert_predicate read, :retryable?, "only a keyed create's"
  end

  def test_an_app_executor_is_handed_one_keyless_resend_of_a_refused_minted_key
    refusal = executor_reply(status: 400, body: refusal_body("idempotency_unsupported"), headers: HONOURED)
    executor = ScriptedExecutor.new(refusal, executor_reply(status: 201, body: CARD))
    create_card(executor_client(executor))
    keyed, keyless = executor.requests

    assert_match KEY_FORM, keyed.header("Idempotency-Key")
    assert_nil keyless.header("Idempotency-Key")
    refute keyless.idempotent
    assert_equal 1, keyless.retry_policy.max_attempts
  end

  def test_an_app_executors_revalidated_2xx_does_not_withdraw_support
    revalidated = Fizzy::ExecutorResponse.new(status: 200, headers: JSON_HEADERS, body: BOARD.to_json,
      not_modified: true)
    executor = ScriptedExecutor.new(executor_reply(headers: HONOURED), revalidated, executor_reply)
    fizzy = executor_client(executor)
    2.times { get_board(fizzy) }

    assert_predicate fizzy.http.idempotency, :honoured?
    get_board(fizzy)

    assert_equal :not_honoured, fizzy.http.idempotency.state, "the control: a 2xx from the origin withdraws"
  end

  def test_an_app_executors_write_flagged_not_modified_still_withdraws_support
    # not_modified counts on a GET answered 2xx only: on a create's 201 the
    # flag is the executor's mistake, and the 2xx without the header withdraws.
    flagged = Fizzy::ExecutorResponse.new(status: 201, headers: JSON_HEADERS, body: CARD.to_json, not_modified: true)
    executor = ScriptedExecutor.new(executor_reply(headers: HONOURED), flagged)
    fizzy = executor_client(executor)
    get_board(fizzy)

    assert_predicate fizzy.http.idempotency, :honoured?
    create_card(fizzy)

    assert_equal :not_honoured, fizzy.http.idempotency.state
  end

  def test_require_under_an_app_executor
    # Lowercase, as a Net::HTTP-style executor hands names back.
    executor = ScriptedExecutor.new(executor_reply(headers: { "freshness" => "fresh" }), executor_reply)
    fizzy = executor_client(executor)
    options = Fizzy::RequestOptions.new(freshness: :require)
    get_board(fizzy, request_options: options)
    error = assert_raises(Fizzy::NotConfirmedError) { get_board(fizzy, request_options: options) }

    assert_equal "unknown", error.freshness
  end

  def test_a_wrapped_default_executor_retries_an_honoured_create_with_its_key
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: provider)
    fizzy = executor_client(default)
    stub_replies(:post, cards_url, { status: 201, body: CARD, headers: HONOURED },
      { status: 409, body: refusal_body("idempotency_in_progress"), headers: HONOURED.merge("Retry-After" => "0") },
      { status: 201, body: CARD })
    2.times { create_card(fizzy) }

    assert_equal 3, @sent.size
    assert_equal sent_header(1, "Idempotency-Key"), sent_header(2, "Idempotency-Key")
    assert_nil sent_header(1, "Fresh-After"), "the wrapped executor adds nothing of its own"
  end

  def test_a_wrapped_default_executor_sends_an_idempotent_post_keyless
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: provider)
    fizzy = executor_client(default)
    stub_replies(:post, "#{BASE}/#{ACCOUNT}/cards/2/closure.json", { status: 503, body: {} })

    error = assert_raises(Fizzy::APIError) { fizzy.cards.close(account_id: ACCOUNT, card_number: 2) }
    assert_equal 3, @sent.size, "retried as declared, as before"
    assert(@sent.none? { |headers| headers.key?("Idempotency-Key") })
    assert_nil error.idempotency_key
  end
end
