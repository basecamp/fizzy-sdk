# frozen_string_literal: true

require_relative "test_helper"
require "webmock"
require "net/http"

# The request executor seam (README, "Request executor"; basecamp-sdk SPEC §13
# "Request Executor"): an app executor gets each request once, built and
# validated by the SDK, and its reply or failure maps as the default stack's
# would. The default executor is today's stack and passes the shipped suite.
class FizzyExecutorTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  BOARD = { "id" => "7", "name" => "B" }.freeze
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze

  # Records every request's start and end.
  class RecordingHooks
    include Fizzy::Hooks

    attr_reader :events

    def initialize
      @events = []
    end

    def on_request_start(info) = @events << [ :start, info.method, info.url, info.attempt ]
    def on_request_end(info, result) = @events << [ :end, result.status_code, result.error ]
  end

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

  # An executor that answers from a script and records what it was handed.
  class ScriptedExecutor
    attr_reader :requests

    def initialize(*replies, &block)
      @replies = replies
      @block = block
      @requests = []
    end

    def call(request)
      @requests << request
      @block ? @block.call(request) : @replies.shift || Fizzy::ExecutorResponse.new(status: 200, body: "{}")
    end
  end

  # A cancellation: like Timeout.timeout's, not a StandardError.
  class Cancelled < Exception # rubocop:disable Lint/InheritException -- a cancellation, not an error
  end

  def setup
    @config = Fizzy::Config.new(base_url: BASE, base_delay: 0.001, max_jitter: 0.0)
  end

  def teardown
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def with_webmock
    WebMock.enable!
    WebMock.disable_net_connect!
    yield
  end

  def json(status, body, headers = {})
    Fizzy::ExecutorResponse.new(status: status, headers: JSON_HEADERS.merge(headers), body: body.to_json)
  end

  def client(executor, **kwargs)
    Fizzy::Client.new(config: @config, executor: executor, **kwargs)
  end

  def provider = Fizzy::StaticTokenProvider.new("secret-token")

  def sole(items)
    assert_equal 1, items.size
    items.first
  end

  def default_executor(**kwargs)
    Fizzy::DefaultExecutor.new(config: @config, token_provider: provider, **kwargs)
  end

  # -- construction --

  def test_construction_needs_no_token
    assert_kind_of Fizzy::Client, Fizzy::Client.new(config: @config, executor: ScriptedExecutor.new)
    assert_kind_of Fizzy::Client, Fizzy.client(executor: ScriptedExecutor.new)
    assert_raises(ArgumentError) { Fizzy::Client.new(config: @config) }
  end

  def test_executor_with_faraday_is_refused
    error = assert_raises(Fizzy::UsageError) { client(ScriptedExecutor.new, faraday: ->(_) { }) }
    assert_match(/cannot be combined/, error.message)
  end

  def test_executor_must_respond_to_call
    assert_raises(Fizzy::UsageError) { client(Object.new) }
  end

  def test_configure_is_refused_before_execute
    executor = ScriptedExecutor.new
    options = Fizzy::RequestOptions.new(configure: ->(_) { })

    error = assert_raises(Fizzy::UsageError) { client(executor).boards.get(account_id: "1", board_id: "7", request_options: options) }

    assert_match(/configure/, error.message)
    assert_empty executor.requests
  end

  def test_upload_progress_capability
    declares = ScriptedExecutor.new
    def declares.supports_upload_progress? = true

    assert client(declares).supports_upload_progress?
    refute client(ScriptedExecutor.new).supports_upload_progress?
    assert Fizzy::Client.new(config: @config, token_provider: provider).supports_upload_progress?
    assert Fizzy::Executor.supports_upload_progress?(default_executor)
  end

  # -- the request --

  def test_request_carries_operation_url_headers_and_options
    executor = ScriptedExecutor.new(json(200, BOARD))
    options = Fizzy::RequestOptions.new(values: { probe: 1 }, headers: { "X-Trace" => "t" })

    client(executor, token_provider: provider).boards.get(account_id: "1", board_id: "7", request_options: options)

    request = sole(executor.requests)
    assert_equal "GetBoard", request.operation_id
    assert_equal "GetBoard", request.operation.operation
    assert_equal "boards", request.operation.service
    assert_equal "GET", request.method
    assert_equal "#{BASE}/1/boards/7", request.url
    assert_equal({ "User-Agent" => Fizzy::Http::USER_AGENT, "Accept" => "application/json", "X-Trace" => "t" },
      request.headers)
    assert request.headers.frozen?
    assert_nil request.header("Authorization")
    assert_same options, request.request_options
    assert request.idempotent?
  end

  def test_a_raw_call_carries_no_operation_and_empty_options
    executor = ScriptedExecutor.new

    client(executor).get("/1/x.json")

    request = sole(executor.requests)
    assert_nil request.operation
    assert_nil request.operation_id
    assert_same Fizzy::RequestOptions::EMPTY, request.request_options
  end

  def test_json_body_is_bytes_and_post_is_not_idempotent
    executor = ScriptedExecutor.new(json(201, BOARD))

    client(executor).boards.create(account_id: "1", name: "Plans")

    request = sole(executor.requests)
    assert_equal "POST", request.method
    assert request.body.bytes?
    assert_equal({ "name" => "Plans" }, JSON.parse(request.body.read_all))
    assert_equal "application/json", request.header("content-type")
    refute request.idempotent?
    assert_equal 1, request.retry_policy.max_attempts
  end

  def test_query_parameters_are_in_the_url
    executor = ScriptedExecutor.new(json(200, []))

    client(executor).get("/1/cards.json", params: { "terms[]" => "a b", "board_ids[]" => "7" })

    assert_equal "#{BASE}/1/cards.json?board_ids%5B%5D=7&terms%5B%5D=a+b", sole(executor.requests).url
  end

  # Fizzy's default stack retries every method but POST, unless an operation
  # says otherwise; the retry policy and idempotent flag say the same.
  def test_the_request_carries_the_default_stacks_retry_matrix
    executor = ScriptedExecutor.new { json(200, BOARD) }
    c = client(executor)

    c.boards.get(account_id: "1", board_id: "7")
    c.boards.update(account_id: "1", board_id: "7", name: "x")
    c.boards.delete(account_id: "1", board_id: "7")
    c.cards.unpin(account_id: "1", card_number: 1)
    c.boards.publish_board(account_id: "1", board_id: "7")
    c.boards.create(account_id: "1", name: "x")

    seen = executor.requests.map { |r| [ r.operation_id, r.idempotent?, r.retry_policy.max_attempts ] }
    assert_equal [ [ "GetBoard", true, 3 ], [ "UpdateBoard", true, 3 ], [ "DeleteBoard", true, 3 ],
                   [ "UnpinCard", false, 1 ], [ "PublishBoard", true, 3 ], [ "CreateBoard", false, 1 ] ], seen
    assert executor.requests.first.retry_policy.retries?(503)
    assert executor.requests.first.retry_policy.retries?(429)
    refute executor.requests.first.retry_policy.retries?(404)
  end

  # -- statuses and outcomes --

  def test_a_503_get_is_executed_once
    executor = ScriptedExecutor.new(json(503, { "error" => "down" }))

    error = assert_raises(Fizzy::APIError) { client(executor).boards.get(account_id: "1", board_id: "7") }

    assert_equal 503, error.http_status
    assert error.retryable?
    assert_equal 1, executor.requests.size
  end

  def test_a_401_is_executed_once_and_the_provider_is_never_called
    refreshing = RefreshingProvider.new
    executor = ScriptedExecutor.new(json(401, {}))

    error = assert_raises(Fizzy::AuthError) { client(executor, token_provider: refreshing).get("/1/x.json") }

    assert_equal 401, error.http_status
    assert_equal 1, executor.requests.size
    assert_equal 0, refreshing.refresh_count
  end

  def test_a_429_keeps_retry_after_and_a_request_id
    executor = ScriptedExecutor.new(json(429, {}, "Retry-After" => "7", "X-Request-Id" => "req-1"))

    error = assert_raises(Fizzy::RateLimitError) { client(executor).get("/1/x.json") }

    assert_equal 7, error.retry_after
    assert_equal "req-1", error.request_id
    assert_equal 1, executor.requests.size
  end

  def test_redirects_and_304_are_api_errors_naming_only_the_origin
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 302, headers: { "Location" => "https://cdn.example/signed?sig=secret" }),
      Fizzy::ExecutorResponse.new(status: 304)
    )
    c = client(executor)

    redirect = assert_raises(Fizzy::APIError) { c.get("/1/x.json") }
    not_modified = assert_raises(Fizzy::APIError) { c.get("/1/x.json") }

    assert_equal [ 302, 304 ], [ redirect.http_status, not_modified.http_status ]
    assert_includes redirect.message, "https://cdn.example"
    refute_includes redirect.message, "secret"
  end

  def test_cache_miss_maps_to_cache_miss
    executor = ScriptedExecutor.new { raise Fizzy::Executor::CacheMiss }

    error = assert_raises(Fizzy::CacheMissError) { client(executor).get("/1/x.json") }

    assert_equal "cache_miss", error.code
    assert_equal Fizzy::ExitCode::CACHE_MISS, error.exit_code
    assert_nil error.http_status
    refute error.retryable?
    assert_kind_of Fizzy::Executor::CacheMiss, error.cause
  end

  def test_a_504_answering_only_if_cached_is_cache_miss
    executor = ScriptedExecutor.new(json(504, {}))
    options = Fizzy::RequestOptions.new(headers: { "cache-control" => "max-age=0, Only-If-Cached" })

    error = assert_raises(Fizzy::CacheMissError) { client(executor).get("/1/x.json", request_options: options) }

    assert_equal 504, error.http_status
    refute error.retryable?
  end

  def test_a_504_without_only_if_cached_is_an_api_error
    error = assert_raises(Fizzy::APIError) { client(ScriptedExecutor.new(json(504, {}))).get("/1/x.json") }

    assert_equal 504, error.http_status
    assert error.retryable?
  end

  def test_timeouts_map_to_a_retryable_network_error
    [ Fizzy::Executor::Timeout.new, ::Timeout::Error.new, Net::ReadTimeout.new, Net::OpenTimeout.new ].each do |raised|
      error = assert_raises(Fizzy::NetworkError, raised.class.name) do
        client(ScriptedExecutor.new { raise raised }).get("/1/x.json")
      end
      assert error.retryable?
      assert_same raised, error.cause
    end
  end

  def test_cancellation_propagates_unwrapped_and_ends_the_request
    hooks = RecordingHooks.new
    cancelled = Cancelled.new

    raised = assert_raises(Cancelled) { client(ScriptedExecutor.new { raise cancelled }, hooks: hooks).get("/1/x.json") }

    assert_same cancelled, raised
    assert_equal [ :start, :end ], hooks.events.map(&:first)
    assert_same cancelled, hooks.events.last.last
  end

  # Thread#kill runs ensure blocks but no rescue: the request still ends.
  def test_killing_the_thread_inside_the_executor_still_ends_the_request
    hooks = RecordingHooks.new
    entered = Queue.new
    executor = ScriptedExecutor.new do
      entered << true
      Queue.new.pop
    end
    c = client(executor, hooks: hooks)

    thread = Thread.new { c.get("/1/x.json") }
    entered.pop
    thread.kill
    thread.join

    assert_equal [ :start, :end ], hooks.events.map(&:first)
    assert_nil hooks.events.last.last
  end

  # A listener on 127.0.0.1 that takes one request at a time, signals once it
  # has read the request's head, and holds it unanswered until stopped.
  class HoldingListener
    attr_reader :arrived

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @arrived = Queue.new
      @held = []
      @thread = Thread.new do
        loop do
          socket = @server.accept
          @held << socket
          while (line = socket.gets) && line != "\r\n"; end
          @arrived << true
        end
      rescue IOError, Errno::EBADF
        nil
      end
    end

    def origin = "http://127.0.0.1:#{@server.addr[1]}"

    def stop
      @server.close
      @held.each(&:close)
      @thread.join(1)
    end
  end

  # Kills the thread running the block once the listener holds its request.
  def kill_once_sent(listener, &block)
    thread = Thread.new(&block)
    arrived = listener.arrived.pop(timeout: 5)
    thread.kill
    thread.join
    assert arrived, "the listener never saw the request"
  end

  # Thread#kill while Faraday waits on the server raises nothing and runs only
  # ensure: the default stack's attempt still ends, with no status and no error.
  def test_killing_the_thread_while_the_default_stack_waits_still_ends_the_attempt
    listener = HoldingListener.new
    config = Fizzy::Config.new(base_url: listener.origin)
    hooks = RecordingHooks.new
    c = Fizzy::Client.new(config: config, token_provider: provider, hooks: hooks)

    kill_once_sent(listener) { c.get("/1/x.json") }
    kill_once_sent(listener) { c.post_raw("/1/up", body: Fizzy::RequestBody.bytes("abc"), content_type: "text/plain") }

    assert_equal [ :start, :end, :start, :end ], hooks.events.map(&:first)
    hooks.events.select { |event| event.first == :end }.each { |event| assert_equal [ :end, nil, nil ], event }
  ensure
    listener&.stop
  end

  # An app executor delegating to an instrumented DefaultExecutor: a kill once
  # the delegated send reaches the server ends both the client's request and
  # the default executor's own attempt.
  def test_killing_the_thread_inside_a_delegated_default_executor_ends_both_requests
    listener = HoldingListener.new
    config = Fizzy::Config.new(base_url: listener.origin)
    outer = RecordingHooks.new
    inner = RecordingHooks.new
    default = Fizzy::DefaultExecutor.new(config: config, token_provider: provider, hooks: inner)
    c = Fizzy::Client.new(config: config, executor: ->(request) { default.call(request) }, hooks: outer)

    kill_once_sent(listener) { c.get("/1/x.json") }

    assert_equal [ :start, :end ], outer.events.map(&:first)
    assert_equal [ :start, :end ], inner.events.map(&:first)
    assert_equal [ :end, nil, nil ], inner.events.last
  ensure
    listener&.stop
  end

  def test_an_invalid_reply_is_a_usage_error_and_ends_the_request
    [ nil, "200", Fizzy::ExecutorResponse.new(status: 100), Fizzy::ExecutorResponse.new(status: 600),
      Fizzy::ExecutorResponse.new(status: "200"), Fizzy::ExecutorResponse.new(status: 200, headers: [ %w[a b] ]) ].each do |reply|
      hooks = RecordingHooks.new
      error = assert_raises(Fizzy::UsageError, reply.inspect) { client(ScriptedExecutor.new { reply }, hooks: hooks).get("/1/x.json") }
      assert_equal [ :start, :end ], hooks.events.map(&:first)
      assert_same error, hooks.events.last.last
    end
  end

  def test_a_duck_typed_reply_is_read
    reply = Struct.new(:status, :headers, :body).new(200, { "content-type" => "application/json" }, BOARD.to_json)

    assert_equal BOARD, client(ScriptedExecutor.new { reply }).boards.get(account_id: "1", board_id: "7")
  end

  # -- the executor's own errors (#1172) --

  def test_an_executor_error_reaches_the_caller_as_the_same_instance_with_its_cause_and_backtrace
    raised = begin
      begin
        raise IOError, "inner"
      rescue IOError
        raise ArgumentError, "the app's own"
      end
    rescue ArgumentError => e
      e
    end
    backtrace = raised.backtrace.dup

    error = assert_raises(ArgumentError) { client(ScriptedExecutor.new { raise raised }).get("/1/x.json") }

    assert_same raised, error
    assert_kind_of IOError, error.cause
    assert_equal backtrace, error.backtrace
  end

  def test_an_executor_error_raised_from_inside_a_callers_rescue_keeps_its_own_cause
    own = KeyError.new("the app's own")
    c = client(ScriptedExecutor.new { raise own })

    error = begin
      raise "the caller's"
    rescue RuntimeError
      assert_raises(KeyError) { c.get("/1/x.json") }
    end

    assert_same own, error
    assert_kind_of RuntimeError, error.cause, "raised by the executor inside the caller's rescue, so that is its cause"
  end

  def test_hooks_see_the_same_instance_the_caller_gets_and_fire_once_with_attempt_one
    hooks = RecordingHooks.new
    own = KeyError.new("the app's own")

    error = assert_raises(KeyError) { client(ScriptedExecutor.new { raise own }, hooks: hooks).get("/1/x.json") }

    assert_same own, error
    assert_equal [ [ :start, "GET", "#{BASE}/1/x.json", 1 ], [ :end, nil, own ] ], hooks.events
  end

  def test_a_fizzy_error_from_the_executor_passes_as_itself
    verdict = Fizzy::ForbiddenError.new

    assert_same verdict, assert_raises(Fizzy::ForbiddenError) { client(ScriptedExecutor.new { raise verdict }).get("/1/x.json") }
  end

  def test_a_page_walk_surfaces_an_executor_error_on_a_later_page_unchanged
    own = KeyError.new("page 2")
    executor = ScriptedExecutor.new do |request|
      raise own if request.url.include?("page=2")

      json(200, [ BOARD ], "Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\"")
    end

    assert_same own, assert_raises(KeyError) { client(executor).boards.list(account_id: "1").to_a }
  end

  # -- walks and page reads --

  def test_a_walk_executes_once_per_page_with_the_options
    executor = ScriptedExecutor.new(
      json(200, [ BOARD ], "Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\""),
      json(200, [ BOARD ])
    )
    options = Fizzy::RequestOptions.new(values: { k: 1 })

    assert_equal 2, client(executor).boards.list(account_id: "1", request_options: options).to_a.size

    assert_equal [ "#{BASE}/1/boards.json", "#{BASE}/1/boards.json?page=2" ], executor.requests.map(&:url)
    executor.requests.each do |request|
      assert_equal "ListBoards", request.operation_id
      assert_same options, request.request_options
    end
  end

  def test_a_walk_refuses_a_link_off_the_api_origin
    executor = ScriptedExecutor.new(json(200, [ BOARD ], "Link" => "<https://evil.example/1/boards.json?page=2>; rel=\"next\""))

    assert_raises(Fizzy::APIError) { client(executor).boards.list(account_id: "1").to_a }
    assert_equal 1, executor.requests.size
  end

  def test_a_page_sibling_hands_its_request_options_and_maps_a_cache_only_miss
    executor = ScriptedExecutor.new(json(200, [ BOARD ], "Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\""), json(504, {}))
    options = Fizzy::RequestOptions.new(headers: { "Cache-Control" => "only-if-cached" })
    c = client(executor)

    page = c.boards.list_page(account_id: "1", request_options: options)
    error = assert_raises(Fizzy::CacheMissError) do
      c.boards.list_page(account_id: "1", continuation: page.next, request_options: options)
    end

    assert_equal 504, error.http_status
    assert_equal [ "ListBoards" ] * 2, executor.requests.map(&:operation_id)
    executor.requests.each { |request| assert_same options, request.request_options }
  end

  def test_walks_resolve_links_against_the_final_url_and_stay_on_the_api_origin
    moved = "#{BASE}/moved/boards.json"
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<boards.json?page=2>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: moved),
      json(200, [ BOARD ])
    )

    client(executor).boards.list(account_id: "1").to_a

    assert_equal "#{BASE}/moved/boards.json?page=2", executor.requests.last.url
  end

  def test_a_walk_follows_an_absolute_link_back_to_the_api_origin_from_a_foreign_final_url
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: "https://cdn.example/1/boards.json"),
      json(200, [ BOARD ])
    )

    assert_equal 2, client(executor).boards.list(account_id: "1").to_a.size
    assert_equal "#{BASE}/1/boards.json?page=2", executor.requests.last.url
  end

  def test_a_walk_refuses_a_relative_link_on_a_foreign_final_url
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "</1/boards.json?page=2>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: "https://cdn.example/1/boards.json")
    )

    assert_raises(Fizzy::APIError) { client(executor).boards.list(account_id: "1").to_a }
    assert_equal 1, executor.requests.size
  end

  # Ported from basecamp-sdk's test_walks_resolve_links_against_each_pages_final_url:
  # every page's link resolves against that page's own final URL, not the first's.
  def test_walks_resolve_each_pages_link_against_that_pages_final_url
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<next.json?page=2>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: "#{BASE}/1/moved/first.json"),
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<after.json?page=3>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: "#{BASE}/1/elsewhere/second.json"),
      json(200, [ BOARD ])
    )

    client(executor).boards.list(account_id: "1").to_a

    assert_equal [ "#{BASE}/1/moved/next.json?page=2", "#{BASE}/1/elsewhere/after.json?page=3" ],
      executor.requests.drop(1).map(&:url)
  end

  # Ported from basecamp-sdk's
  # test_walks_check_a_followed_pages_link_against_the_url_requested_not_its_final_url:
  # a followed page whose final URL is foreign cannot hand the walk a link on
  # that foreign origin; the check is against the URL the SDK requested.
  def test_a_walk_checks_a_followed_pages_link_against_the_url_requested_not_its_final_url
    mirror = "https://mirror.example/1"
    executor = ScriptedExecutor.new(
      json(200, [ BOARD ], "Link" => "<#{BASE}/1/boards.json?page=2>; rel=\"next\""),
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<#{mirror}/third.json?page=3>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: "#{mirror}/second.json"),
      json(200, [ BOARD ])
    )

    assert_raises(Fizzy::APIError) { client(executor).boards.list(account_id: "1").to_a }
    assert_equal 2, executor.requests.size
  end

  def test_a_blank_executor_url_is_no_url
    assert_nil Fizzy::ExecutorResponse.new(status: 200, url: " ").url
    assert_nil Fizzy::ExecutorResponse.new(status: 200, url: "").url
    executor = ScriptedExecutor.new(
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Link" => "<boards.json?page=2>; rel=\"next\"" },
        body: [ BOARD ].to_json, url: " "),
      json(200, [ BOARD ])
    )

    client(executor).boards.list(account_id: "1").to_a

    assert_equal "#{BASE}/1/boards.json?page=2", executor.requests.last.url
  end

  # -- refusals --

  def test_a_raw_call_to_another_origin_is_refused_before_execute
    executor = ScriptedExecutor.new

    assert_raises(Fizzy::UsageError) { client(executor).get("https://elsewhere.example/x.json") }
    assert_raises(Fizzy::UsageError) { client(executor).post_raw("https://elsewhere.example/up", body: "b", content_type: "text/plain") }
    assert_empty executor.requests
  end

  # The default executor takes its URL from the request an app hands it, past
  # #request's build_url; one off the API origin is refused before anything is
  # sent, so neither credential reaches it.
  def test_the_default_executor_refuses_a_request_off_the_api_origin_with_nothing_sent
    with_webmock do
      stub_request(:any, /.*/).to_return(status: 200, body: "[]", headers: JSON_HEADERS)

      [ Fizzy::DefaultExecutor.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("bearer-secret")),
        Fizzy::DefaultExecutor.new(config: @config, auth_strategy: Fizzy::CookieAuth.new("session-secret")) ].each do |default|
        [ "https://elsewhere.example/1/boards.json?sig=1", "https://user:pw@fizzy.do/1/boards.json",
          "http://fizzy.do/1/boards.json", "http://user:pw@127.0.0.1:9/1/boards.json" ].each do |target|
          error = assert_raises(Fizzy::UsageError, target) do
            default.call(Fizzy::ExecutorRequest.new(method: "GET", url: target, headers: {}, idempotent: true))
          end
          refute_includes error.message, "sig=1"
        end
      end

      assert_not_requested(:any, /.*/)
    end
  end

  def test_the_default_executor_sends_a_request_on_the_api_origin_with_the_credential
    with_webmock do
      stub_request(:get, "#{BASE}/1/boards.json").to_return(status: 200, body: "[]", headers: JSON_HEADERS)
      default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: Fizzy::CookieAuth.new("session-secret"))

      response = default.call(Fizzy::ExecutorRequest.new(method: "GET", url: "#{BASE}/1/boards.json", headers: {}))

      assert_equal 200, response.status
      assert_requested(:get, "#{BASE}/1/boards.json", headers: { "Cookie" => "session_token=session-secret" })
    end
  end

  def test_a_delegated_default_executor_keeps_a_422_that_faraday_middleware_parsed
    with_webmock do
      stub_request(:post, "#{BASE}/1/boards.json") \
        .to_return(status: 422, body: '{"title":["is too short"]}', headers: JSON_HEADERS)
      default = default_executor(faraday: ->(conn) { conn.response :json })

      error = assert_raises(Fizzy::ValidationError) { client(default).boards.create(account_id: "1", name: "x") }

      assert_equal "title: is too short", error.message
      assert_equal '{"title":["is too short"]}', error.body
    end
  end

  def test_a_delegated_default_executor_maps_a_parsed_400_and_409_as_the_direct_path_does
    with_webmock do
      [ 400, 409 ].each do |status|
        stub_request(:post, "#{BASE}/1/boards.json") \
          .to_return(status: status, body: '{"error":"details"}', headers: JSON_HEADERS)
        direct = assert_raises(Fizzy::Error) do
          Fizzy::Client.new(config: @config, token_provider: provider, faraday: ->(conn) { conn.response :json }) \
            .boards.create(account_id: "1", name: "x")
        end
        delegated = assert_raises(Fizzy::Error) do
          client(default_executor(faraday: ->(conn) { conn.response :json })).boards.create(account_id: "1", name: "x")
        end

        assert_equal [ direct.class, direct.message ], [ delegated.class, delegated.message ], "HTTP #{status}"
      end
    end
  end

  def test_a_raw_upload_hands_over_a_request_body
    executor = ScriptedExecutor.new(json(201, {}))
    body = Fizzy::RequestBody.stream(length: 3) { StringIO.new("abc") }

    client(executor).post_raw("/1/up", body: body, content_type: "text/plain")

    request = sole(executor.requests)
    assert_equal "text/plain", request.header("Content-Type")
    assert_equal "abc", request.body.read_all
    refute request.idempotent?
  end

  # The flow wraps its executor, and the wrapper is callable whatever it
  # wraps: a bad executor is refused when the flow is built, as Client refuses
  # it, not with a NoMethodError on the first send.
  def test_magic_link_flow_refuses_a_bad_executor_at_construction
    error = assert_raises(Fizzy::UsageError) { Fizzy::MagicLinkFlow.new(executor: Object.new) }
    assert_match(/respond to #call/, error.message)

    faraday = ->(conn) { conn }
    error = assert_raises(Fizzy::UsageError) do
      Fizzy::MagicLinkFlow.new(executor: ScriptedExecutor.new, faraday: faraday)
    end
    assert_match(/cannot be combined/, error.message)
  end

  def test_magic_link_flow_hands_the_executor_the_pending_cookie_on_redeem_only
    executor = ScriptedExecutor.new(json(201, { "pending_authentication_token" => "p 1/é" }),
      json(200, { "session_token" => "s", "requires_signup_completion" => false }))
    flow = Fizzy::MagicLinkFlow.new(executor: executor)

    flow.create_session(email_address: "a@example.com")
    assert_equal({ "session_token" => "s", "requires_signup_completion" => false }, flow.redeem(code: "123456"))

    assert_equal [ "CreateSession", "RedeemMagicLink" ], executor.requests.map(&:operation_id)
    create, redeem = executor.requests
    assert_nil create.header("Cookie")
    assert_nil create.header("Authorization")
    assert_equal "pending_authentication_token=p%201%2F%C3%A9", redeem.header("Cookie")
    assert_nil redeem.header("Authorization")
    assert_nil flow.pending_token
  end

  def test_magic_link_flow_resumed_on_an_executor_sends_the_resumed_cookie
    executor = ScriptedExecutor.new(json(200, { "session_token" => "s", "requires_signup_completion" => false }))

    Fizzy::MagicLinkFlow.new(executor: executor, pending_token: "resumed").redeem(code: "123456")

    assert_equal "pending_authentication_token=resumed", sole(executor.requests).header("Cookie")
  end

  def test_magic_link_flow_on_an_executor_refuses_a_caller_cookie
    executor = ScriptedExecutor.new
    flow = Fizzy::MagicLinkFlow.new(executor: executor, pending_token: "resumed")

    assert_raises(Fizzy::UsageError) do
      flow.redeem(code: "123456", request_options: Fizzy::RequestOptions.new(headers: { "Cookie" => "session_token=theirs" }))
    end
    assert_empty executor.requests
    assert_equal "resumed", flow.pending_token
  end

  def test_magic_link_flow_cookie_executor_keeps_the_apps_upload_progress
    reporting = ScriptedExecutor.new
    def reporting.supports_upload_progress? = true

    assert Fizzy::Executor.supports_upload_progress?(Fizzy::MagicLinkFlow::FlowCookieExecutor.new(reporting, "c=1"))
    refute Fizzy::Executor.supports_upload_progress?(Fizzy::MagicLinkFlow::FlowCookieExecutor.new(ScriptedExecutor.new, "c=1"))
  end

  # -- the default executor --

  def test_the_default_executor_passes_executor_conformance
    report = Fizzy::ExecutorConformance.run(default_executor)

    assert report.passed?, report.to_s
    assert_equal %w[
      sends-as-given statuses-pass-through non-idempotent-once write-redirect-not-followed cache-miss revalidation
      error-keeps-stored redirected-read-whole streaming-body read-your-writes cancellation errors-pass-through
      not-modified
    ], report.results.map(&:name)
  end

  def test_an_executor_that_stores_a_stale_read_fails_read_your_writes
    report = Fizzy::ExecutorConformance.run(StoringExecutor.new(:keeps_what_the_origin_sent),
      cases: %w[read-your-writes])

    assert_match(/the cache-only read after it gave .*, not cache_miss/, report["read-your-writes"].message.to_s)
  end

  def test_an_executor_that_drops_fresh_after_fails_read_your_writes
    inner = default_executor
    dropping = lambda do |request|
      inner.call(request).then do |response|
        response.with(headers: response.headers.reject { |name, _| name.casecmp?("Fresh-After") })
      end
    end
    report = Fizzy::ExecutorConformance.run(dropping, cases: %w[read-your-writes])

    assert_match(/the read reached the server with Fresh-After nil/, report["read-your-writes"].message.to_s)
  end

  def test_unknown_conformance_cases_are_refused
    assert_raises(Fizzy::UsageError) { Fizzy::ExecutorConformance.run(default_executor, cases: [ "nope" ]) }
  end

  def test_an_executor_that_retries_a_non_idempotent_request_fails_conformance
    default = default_executor
    retrying = lambda do |request|
      response = default.call(request)
      response.status >= 500 ? default.call(request) : response
    end

    report = Fizzy::ExecutorConformance.run(retrying, cases: %w[non-idempotent-once])

    refute report.passed?
    assert_match(/reached the server 2 times/, report["non-idempotent-once"].message)
  end

  def test_an_executor_that_raises_on_an_error_status_fails_conformance
    default = default_executor
    raising = lambda do |request|
      response = default.call(request)
      raise "status #{response.status}" if response.status >= 400

      response
    end

    refute Fizzy::ExecutorConformance.run(raising, cases: %w[statuses-pass-through]).passed?
  end

  def test_an_executor_that_drops_headers_fails_conformance
    default = default_executor
    dropping = ->(request) { default.call(request.with(headers: request.headers.slice("User-Agent", "Accept", "Content-Type"))) }

    report = Fizzy::ExecutorConformance.run(dropping, cases: %w[sends-as-given])

    assert_match(/X-Conformance-Caller/, report["sends-as-given"].message)
  end

  def test_an_executor_that_appends_a_second_user_agent_fails_conformance
    default = default_executor
    doubling = lambda do |request|
      default.call(request.with(headers: request.headers.merge("User-Agent" => "#{request.header('User-Agent')}, app/1")))
    end

    refute Fizzy::ExecutorConformance.run(doubling, cases: %w[sends-as-given]).passed?
  end

  def test_an_executor_that_swallows_cancellation_fails_conformance
    default = default_executor
    swallowing = lambda do |request|
      default.call(request)
    rescue Exception # rubocop:disable Lint/RescueException -- the failure under test
      Fizzy::ExecutorResponse.new(status: 200, body: "{}")
    end

    refute Fizzy::ExecutorConformance.run(swallowing, cases: %w[cancellation]).passed?
  end

  def test_an_executor_that_leaves_a_cancelled_send_running_fails_conformance
    default = default_executor
    detached = []
    # Hands the caller its cancellation (Thread#raise interrupts the wait)
    # while the send runs on in a thread of its own, holding the exchange.
    detaching = lambda do |request|
      sender = Thread.new { default.call(request) }
      sender.report_on_exception = false
      detached << sender
      sender.value
    end

    report = Fizzy::ExecutorConformance.run(detaching, cases: %w[cancellation])

    assert_match(/cancelling a call held by the server left the request open at the server/,
      report["cancellation"].message)
  ensure
    detached&.each { |sender| sender.join(15) || sender.kill }
  end

  def test_an_executor_that_cancels_one_of_two_held_sends_fails_conformance
    default = default_executor
    detached = []
    # Sends the held GET twice at once (a hedge) and, cancelled, cancels only
    # the first send: the second runs on in a thread of its own, holding its
    # exchange. Every other request passes straight to the default executor.
    hedging = lambda do |request|
      next default.call(request) unless request.url.split("?", 2).first.end_with?("/hold")

      Thread.handle_interrupt(Exception => :never) do
        first, second = Array.new(2) { Thread.new { default.call(request) }.tap { |t| t.report_on_exception = false } }
        detached << second
        begin
          Thread.handle_interrupt(Exception => :immediate) { first.value }
        rescue Exception # rubocop:disable Lint/RescueException -- the cancellation, re-raised
          # Gives the second send time to reach the server, as a hedge already
          # in flight would have, before the first one ends.
          sleep 0.2
          first.kill.join(5)
          raise
        end
      end
    end

    report = Fizzy::ExecutorConformance.run(hedging)

    assert_equal %w[cancellation], report.results.reject(&:passed?).map(&:name), report.to_s
    assert_match(/cancelling a call held by the server left the request open at the server/,
      report["cancellation"].message)
  ensure
    detached&.each { |sender| sender.join(15) || sender.kill }
  end

  def test_an_executor_that_sends_a_cache_only_request_without_only_if_cached_fails_conformance
    default = default_executor
    report = Fizzy::ExecutorConformance.run(stripping_cache_control(default), cases: %w[cache-miss])

    assert_match(%r{a cache-only request to /fresh/direct reached the server without only-if-cached},
      report["cache-miss"].message)
  end

  def test_a_client_call_sent_without_only_if_cached_fails_conformance
    default = default_executor
    stripping = stripping_cache_control(default)
    client_only = ->(request) { request.url.end_with?("/fresh/client") ? stripping.call(request) : default.call(request) }

    report = Fizzy::ExecutorConformance.run(client_only, cases: %w[cache-miss])

    assert_match(%r{a cache-only request to /fresh/client reached the server without only-if-cached},
      report["cache-miss"].message)
  end

  # Sends a cache-only read uncached, throws the answer away and reports a miss.
  def stripping_cache_control(default)
    lambda do |request|
      if Fizzy::Http.only_if_cached?(request.header("Cache-Control"))
        default.call(request.with(headers: request.headers.reject { |name, _| name.casecmp?("Cache-Control") }))
        raise Fizzy::Executor::CacheMiss
      else
        default.call(request)
      end
    end
  end

  def test_an_executor_that_sends_an_upload_twice_fails_conformance
    default = default_executor
    twice = ->(request) { 2.times.map { default.call(request) }.first }

    report = Fizzy::ExecutorConformance.run(twice, cases: %w[streaming-body])

    assert_match(/the server saw 2 uploads, expected 1/, report["streaming-body"].message)
  end

  def test_an_executor_handing_back_a_raw_304_fails_revalidation
    default = default_executor
    revalidating = lambda do |request|
      validated = request.with(headers: request.headers.merge("If-None-Match" => %("v1")))
      default.call(request.url.include?("/boards/") ? validated : request)
    end

    report = Fizzy::ExecutorConformance.run(revalidating, cases: %w[revalidation])

    assert_match(/raw 304 is api_error/, report["revalidation"].message)
  end

  # -- revalidated responses (basecamp-sdk SPEC §13 "Revalidated responses") --

  # Sends through the default executor, adding If-None-Match from what it
  # stored, and answers a 304 with the stored 200, as SPEC §13 asks. flag:
  # marks that stored 200 not_modified, and keeps the URL of each response it
  # marked.
  class RevalidatingExecutor
    attr_reader :validated, :flagged

    def initialize(wire, flag: false)
      @wire = wire
      @flag = flag
      @stored = {}
      @validated = 0
      @flagged = []
    end

    def call(request)
      stored = @stored[request.url]
      sent = stored ? request.with(headers: request.headers.merge("If-None-Match" => stored.headers["ETag"])) : request
      response = @wire.call(sent)
      @validated += 1 if response.status == 304
      @stored[request.url] = response if response.status == 200 && request.method == "GET"
      response.status == 304 && stored ? resolved(stored, request) : response
    end

    private

    def resolved(stored, request)
      @flagged << request.url if @flag
      @flag ? stored.with(not_modified: true) : stored
    end
  end

  # Records each request's from_cache.
  class FromCacheHooks
    include Fizzy::Hooks

    attr_reader :from_cache

    def initialize
      @from_cache = []
    end

    def on_request_end(_info, result)
      @from_cache << result.from_cache
    end
  end

  def flagged_reply(status: 200, body: "{}")
    Fizzy::ExecutorResponse.new(status: status, headers: JSON_HEADERS, body: body, not_modified: true)
  end

  def test_an_executor_response_is_not_modified_only_when_it_says_so
    assert_equal false, Fizzy::ExecutorResponse.new(status: 200).not_modified
    assert_equal false, Fizzy::ExecutorResponse.new(200, {}, "{}", nil).not_modified
    assert_equal true, Fizzy::ExecutorResponse.new(status: 200, not_modified: true).not_modified
    assert_equal true, Fizzy::ExecutorResponse.new(status: 200, not_modified: "yes").not_modified
    assert_equal true, Fizzy::ExecutorResponse.new(status: 200).with(not_modified: true).not_modified
  end

  def test_a_flagged_get_answered_2xx_reaches_the_hooks_as_from_cache
    hooks = FromCacheHooks.new
    client(ScriptedExecutor.new(flagged_reply), hooks: hooks).boards.get(account_id: "1", board_id: "7")
    client(ScriptedExecutor.new, hooks: hooks).boards.get(account_id: "1", board_id: "7")

    assert_equal [ true, false ], hooks.from_cache
  end

  def test_the_flag_is_ignored_off_a_get_or_off_a_2xx
    hooks = FromCacheHooks.new
    client(ScriptedExecutor.new(flagged_reply), hooks: hooks).boards.update(account_id: "1", board_id: "7", name: "R")
    flagged_304 = ScriptedExecutor.new(flagged_reply(status: 304, body: ""))
    error = assert_raises(Fizzy::Error) { client(flagged_304, hooks: hooks).boards.get(account_id: "1", board_id: "7") }

    assert_equal Fizzy::ErrorCode::API, error.code
    assert_equal [ false, false ], hooks.from_cache
  end

  def test_a_duck_typed_reply_without_the_flag_is_not_from_cache
    hooks = FromCacheHooks.new
    duck = Struct.new(:status, :headers, :body)
    client(ScriptedExecutor.new(duck.new(200, {}, "{}")), hooks: hooks).boards.get(account_id: "1", board_id: "7")

    assert_equal [ false ], hooks.from_cache
  end

  def test_the_default_executor_keeps_no_store_and_never_flags
    executor = default_executor
    flagged = 0
    counting = ->(request) { executor.call(request).tap { |r| flagged += 1 if r.not_modified } }
    report = Fizzy::ExecutorConformance.run(counting, cases: %w[revalidation not-modified])

    assert report.passed?, report.to_s
    assert_equal 0, flagged
  end

  def test_an_executor_that_flags_its_revalidations_passes_and_flags_the_probe
    executor = RevalidatingExecutor.new(default_executor, flag: true)
    report = Fizzy::ExecutorConformance.run(executor, cases: %w[revalidation not-modified])

    assert report.passed?, report.to_s
    assert_equal 3, executor.validated,
      "the second client read, the second probe and the network-only probe should each be a 304"
    assert_equal 3, executor.flagged.size,
      "the second client read, the second probe and the network-only probe should all be flagged"
    assert_match(%r{/boards/#{Fizzy::ExecutorConformance::PROBED_ID}\.json\z}, executor.flagged[1])
    assert_match(%r{/boards/#{Fizzy::ExecutorConformance::CACHE_ONLY_PROBED_ID}\.json\z}, executor.flagged.last)
  end

  def test_a_client_on_a_flagging_executor_reports_the_revalidated_read_from_cache
    server = Fizzy::ExecutorConformance::LoopbackServer.new
    config = Fizzy::Config.new(base_url: server.base_url, base_delay: 0.001, max_jitter: 0.0)
    wire = Fizzy::DefaultExecutor.new(config: config, token_provider: provider)
    hooks = FromCacheHooks.new
    c = Fizzy::Client.new(config: config, executor: RevalidatingExecutor.new(wire, flag: true), hooks: hooks)
    reads = Array.new(2) { c.boards.get(account_id: "1", board_id: Fizzy::ExecutorConformance::REVALIDATED_ID.to_s) }

    assert_equal %w[Revalidated Revalidated], reads.map { |read| read["name"] }
    assert_equal [ false, true ], hooks.from_cache
  ensure
    server&.stop
  end

  def test_an_executor_that_flags_a_fresh_200_fails_not_modified
    wire = default_executor
    lying = ->(request) { wire.call(request).then { |r| r.status == 200 ? r.with(not_modified: true) : r } }
    report = Fizzy::ExecutorConformance.run(lying, cases: %w[not-modified])

    refute report.passed?
    assert_match(/probe 1 .*answered its last request 200, not 304/, report["not-modified"].message)
  end

  def test_an_executor_that_flags_an_answer_it_never_asked_the_origin_for_fails_not_modified
    wire = default_executor
    stored = {}
    cache_only = lambda do |request|
      if stored[request.url]
        stored[request.url].with(not_modified: true)
      else
        wire.call(request).tap { |r| stored[request.url] = r if r.status == 200 }
      end
    end
    report = Fizzy::ExecutorConformance.run(cache_only, cases: %w[not-modified])

    refute report.passed?
    assert_match(/probe 2 .*no request/, report["not-modified"].message)
  end

  # Honest on ordinary reads (it flags only the 304s it resolves), but under
  # only-if-cached answers from what it stored and flags that too: forward:
  # sends the request on first, with the stored ETag, and ignores what the
  # server answered.
  class FlagsCacheOnlyHits
    def initialize(wire, forward:)
      @wire = wire
      @inner = RevalidatingExecutor.new(wire, flag: true)
      @forward = forward
      @stored = {}
    end

    def call(request)
      stored = @stored[request.url]
      if Fizzy::Http.only_if_cached?(request.header("Cache-Control")) && stored
        @wire.call(request.with(headers: request.headers.merge("If-None-Match" => stored.headers["ETag"]))) if @forward
        stored.with(not_modified: true)
      else
        @inner.call(request).tap { |r| @stored[request.url] = r if r.status == 200 && request.method == "GET" }
      end
    end
  end

  def test_an_executor_that_flags_a_warm_cache_only_hit_fails_not_modified
    report = Fizzy::ExecutorConformance.run(FlagsCacheOnlyHits.new(default_executor, forward: false),
      cases: %w[not-modified])

    refute report.passed?
    assert_match(/the cache-only probe came back not_modified, but no request reached the server/,
      report["not-modified"].message)
  end

  def test_an_executor_that_flags_a_cache_only_read_the_server_answered_504_fails_not_modified
    report = Fizzy::ExecutorConformance.run(FlagsCacheOnlyHits.new(default_executor, forward: true),
      cases: %w[not-modified])

    refute report.passed?
    assert_match(/the cache-only probe came back not_modified, but the server answered its last request 504/,
      report["not-modified"].message)
  end

  # Honest on ordinary and cache-only reads (it flags only the 304s it
  # resolves), but under no-cache either answers from what it stored without
  # sending anything (fresh: false), or sends the read with no validator and
  # flags the origin's fresh 200 (fresh: true).
  class FlagsNetworkOnlyReads
    def initialize(wire, fresh:)
      @wire = wire
      @inner = RevalidatingExecutor.new(wire, flag: true)
      @fresh = fresh
      @stored = {}
    end

    def call(request)
      stored = @stored[request.url]
      if request.header("Cache-Control") == "no-cache" && stored
        (@fresh ? @wire.call(request) : stored).with(not_modified: true)
      else
        @inner.call(request).tap { |r| @stored[request.url] = r if r.status == 200 && request.method == "GET" }
      end
    end
  end

  def test_an_executor_that_flags_a_network_only_local_hit_fails_not_modified
    report = Fizzy::ExecutorConformance.run(FlagsNetworkOnlyReads.new(default_executor, fresh: false),
      cases: %w[not-modified])

    refute report.passed?
    assert_match(/the network-only probe came back not_modified, but no request reached the server/,
      report["not-modified"].message)
  end

  def test_an_executor_that_flags_a_network_only_fresh_200_fails_not_modified
    report = Fizzy::ExecutorConformance.run(FlagsNetworkOnlyReads.new(default_executor, fresh: true),
      cases: %w[not-modified])

    refute report.passed?
    assert_match(/the network-only probe came back not_modified, but the server answered its last request 200/,
      report["not-modified"].message)
  end

  # Honest about what it stores and sends (it sends its stored validator
  # under no-cache too), but marks every network-only success, the origin's
  # fresh 200 for a changed resource included.
  class FlagsEveryNetworkOnlySuccess
    def initialize(wire)
      @inner = RevalidatingExecutor.new(wire, flag: true)
    end

    def call(request)
      response = @inner.call(request)
      network_only = request.header("Cache-Control") == "no-cache"
      network_only && response.status == 200 ? response.with(not_modified: true) : response
    end
  end

  def test_an_executor_that_flags_a_changed_network_only_read_fails_not_modified
    report = Fizzy::ExecutorConformance.run(FlagsEveryNetworkOnlySuccess.new(default_executor),
      cases: %w[not-modified])

    refute report.passed?
    assert_match(/the changed network-only probe came back not_modified, but the server answered its last request 200/,
      report["not-modified"].message)
  end

  def test_an_executor_that_flags_a_304_with_another_body_fails_not_modified
    inner = RevalidatingExecutor.new(default_executor, flag: true)
    changed = lambda do |request|
      probed = request.url.include?("/boards/#{Fizzy::ExecutorConformance::PROBED_ID}")
      inner.call(request).then { |r| r.not_modified && probed ? r.with(body: %({"name":"Changed"})) : r }
    end
    report = Fizzy::ExecutorConformance.run(changed, cases: %w[not-modified])

    refute report.passed?
    assert_match(/probe 2 .*expected the stored 200/, report["not-modified"].message)
  end

  def test_an_executor_that_retries_a_cache_only_miss_fails_conformance
    default = default_executor
    retrying = ->(request) { 2.times.map { default.call(request) }.last }

    refute Fizzy::ExecutorConformance.run(retrying, cases: %w[cache-miss]).passed?
  end

  def test_errors_pass_through_never_calls_the_apps_executor
    called = false

    report = Fizzy::ExecutorConformance.run(->(_) { called = true }, cases: %w[errors-pass-through])

    assert report.passed?, report.to_s
    refute called
  end

  def test_the_default_executor_sends_the_request_headers_as_given_not_the_options_again
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return(status: 200, body: "{}")
      options = Fizzy::RequestOptions.new(headers: { "X-Tag" => "options" })
      request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{BASE}/1/x.json",
        headers: { "User-Agent" => "app/1", "Accept" => "application/json", "X-Tag" => "request" },
        request_options: options)

      response = default_executor.call(request)

      assert_equal 200, response.status
      assert_requested(:get, "#{BASE}/1/x.json", times: 1) do |req|
        req.headers["X-Tag"] == "request" && req.headers["User-Agent"] == "app/1" &&
          req.headers["Authorization"] == "Bearer secret-token"
      end
    end
  end

  def test_the_default_executor_hands_back_every_status_and_honours_the_policy
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return(status: 503, body: "{}", headers: { "Retry-After" => "0" })
      once = Fizzy::ExecutorRequest.new(method: "GET", url: "#{BASE}/1/x.json", idempotent: true,
        retry_policy: Fizzy::RetryPolicy.once)
      derived = once.with(retry_policy: nil)

      assert_equal 503, default_executor.call(once).status
      assert_requested(:get, "#{BASE}/1/x.json", times: 1)
      WebMock::RequestRegistry.instance.reset!
      assert_equal 503, default_executor.call(derived).status
      assert_requested(:get, "#{BASE}/1/x.json", times: 3)
    end
  end

  def test_the_default_executor_answers_an_only_if_cached_504_once
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return(status: 504, body: "{}")
      request = Fizzy::ExecutorRequest.new(method: "GET", url: "#{BASE}/1/x.json", idempotent: true,
        headers: { "Cache-Control" => "only-if-cached" })

      assert_equal 504, default_executor.call(request).status
      assert_requested(:get, "#{BASE}/1/x.json", times: 1)
    end
  end

  def test_a_client_on_the_default_stack_maps_an_only_if_cached_504_to_cache_miss_once
    with_webmock do
      stub_request(:get, "#{BASE}/1/boards.json").to_return(status: 504, body: "{}")
      c = Fizzy::Client.new(config: @config, token_provider: provider)
      options = Fizzy::RequestOptions.new(headers: { "Cache-Control" => "only-if-cached" })

      error = assert_raises(Fizzy::CacheMissError) { c.boards.list(account_id: "1", request_options: options).to_a }

      assert_equal 504, error.http_status
      assert_requested(:get, "#{BASE}/1/boards.json", times: 1)
    end
  end

  # A refresh belongs to the 401 that made it: a skip_auth 401 (a magic-link
  # step) answered on the same executor between that refresh and its replay
  # neither cancels the replay nor is replayed itself.
  def test_a_refreshed_401_replays_whatever_another_request_answers_meanwhile
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return({ status: 401 }, { status: 200, body: "{}" })
      stub_request(:post, "#{BASE}/session/magic_link.json").to_return(status: 401, body: "{}")
      refreshing = RefreshingProvider.new
      flow_statuses = []
      default = nil
      hooks = Class.new(Fizzy::NoopHooks) do
        define_method(:on_request_end) do |info, result|
          next unless info.url.end_with?("/1/x.json") && result.status_code == 401

          flow_statuses << default.call(Fizzy::ExecutorRequest.new(method: "POST",
            url: "#{BASE}/session/magic_link.json", headers: { "Cookie" => "pending_authentication_token=p" },
            body: Fizzy::RequestBody.bytes("{}", content_type: "application/json"), skip_auth: true)).status
        end
      end.new
      default = Fizzy::DefaultExecutor.new(config: @config, token_provider: refreshing, hooks: hooks)

      client(default).get("/1/x.json")

      assert_equal [ 401 ], flow_statuses
      assert_equal 1, refreshing.refresh_count
      assert_requested(:get, "#{BASE}/1/x.json", headers: { "Authorization" => "Bearer token-1" })
      assert_requested(:post, "#{BASE}/session/magic_link.json", times: 1)
    end
  end

  def test_a_wrapped_default_executor_replays_a_refreshed_401
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return({ status: 401 }, { status: 200, body: "{}" })
      refreshing = RefreshingProvider.new
      default = Fizzy::DefaultExecutor.new(config: @config, token_provider: refreshing)

      client(default).get("/1/x.json")

      assert_equal 1, refreshing.refresh_count
      assert_requested(:get, "#{BASE}/1/x.json", headers: { "Authorization" => "Bearer token-1" })
    end
  end

  # #266: a redirect off the API origin is refused, not returned.
  def test_a_wrapped_default_executor_refuses_an_off_origin_redirect
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_return(status: 302, headers: { "Location" => "https://evil.example/x" })

      error = assert_raises(Fizzy::UsageError) { client(default_executor).get("/1/x.json") }

      assert_match(/evil\.example/, error.message)
      assert_not_requested(:get, "https://evil.example/x")
    end
  end

  # #268: a transport failure's cause holds nothing of the request.
  def test_a_wrapped_default_executor_surfaces_a_scrubbed_transport_failure
    with_webmock do
      stub_request(:get, "#{BASE}/1/x.json").to_raise(Errno::ECONNREFUSED)

      error = assert_raises(Fizzy::NetworkError) { client(default_executor).get("/1/x.json") }

      refute_includes [ error.inspect, error.cause.inspect, error.full_message ].join, "secret-token"
      assert_nil error.cause.instance_variable_get(:@response)
    end
  end

  # #269: an unsendable credential is refused, statusless, before sending.
  def test_a_wrapped_default_executor_refuses_an_unsendable_credential
    with_webmock do
      stub_request(:any, /.*/)
      default = Fizzy::DefaultExecutor.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("a\r\nb"))

      error = assert_raises(Fizzy::AuthError) { client(default).get("/1/x.json") }

      assert_nil error.http_status
      assert_not_requested(:any, /.*/)
    end
  end

  def test_the_default_executor_streams_a_body_with_its_length_and_progress
    with_webmock do
      stub_request(:post, "#{BASE}/1/up").to_return(status: 201, body: "{}")
      reports = []
      body = Fizzy::RequestBody.stream(length: 6, on_progress: ->(sent, total) { reports << [ sent, total ] }) { StringIO.new("abcdef") }
      c = Fizzy::Client.new(config: @config, token_provider: provider)

      c.post_raw("/1/up", body: body, content_type: "text/plain")

      assert_requested(:post, "#{BASE}/1/up", body: "abcdef", headers: { "Content-Type" => "text/plain", "Content-Length" => "6" })
      assert_equal [ 6, 6 ], reports.last
    end
  end

  # An auth strategy that also sets a header a caller may set.
  class TenantAuth
    include Fizzy::AuthStrategy

    def authenticate(headers)
      headers["Authorization"] = "Bearer secret-token"
      headers["X-Tenant"] = "auth"
    end
  end

  # SPEC §13 "Order on each request": the caller's header replaces a
  # same-named one the SDK does not own, auth's included, on every attempt.
  def test_the_default_executor_keeps_the_callers_header_over_auths_on_every_attempt
    with_webmock do
      sent = []
      stub_request(:get, "#{BASE}/1/x.json").to_return do |req|
        sent << req.headers.select { |name, _| name.casecmp?("X-Tenant") || name.casecmp?("Authorization") }
        sent.size == 1 ? { status: 503, headers: { "Retry-After" => "0" } } : { status: 200, body: "{}" }
      end
      default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: TenantAuth.new)
      options = Fizzy::RequestOptions.new(headers: { "x-tenant" => "caller" })

      client(default).get("/1/x.json", request_options: options)

      assert_equal [ { "Authorization" => "Bearer secret-token", "X-Tenant" => "caller" } ] * 2, sent
    end
  end

  # An auth strategy that writes credentials and also the descriptive headers
  # the executor request already carries.
  class DescribingAuth
    include Fizzy::AuthStrategy

    def authenticate(headers)
      headers["Authorization"] = "Bearer secret-token"
      headers["Cookie"] = "session_token=auth"
      headers["Accept"] = "application/xml"
      headers["User-Agent"] = "strategy/1.0"
      headers["Content-Type"] = "text/plain"
    end
  end

  # After the auth strategy runs on an attempt, the executor request's own
  # Accept, User-Agent and Content-Type go back on over the strategy's; only
  # the credentials (Authorization, Cookie) stay the strategy's. A request
  # without a body sends no Content-Type, whatever the strategy wrote. The
  # stack follows no redirect, so a 303 is the answer and nothing follows it.
  def test_the_executor_requests_descriptive_headers_win_over_the_auth_strategys_on_every_send
    with_webmock do
      sent = []
      record = lambda do |req|
        sent << [ req.method, req.uri.path ] + %w[Accept User-Agent Content-Type Authorization Cookie].map { |name|
          req.headers.select { |key, _| key.casecmp?(name) }.values
        }
      end
      stub_request(:post, "#{BASE}/1/x.json").to_return do |req|
        record.(req)
        { status: 303, headers: { "Location" => "#{BASE}/1/x/7.json" } }
      end
      stub_request(:get, "#{BASE}/1/x.json").to_return do |req|
        record.(req)
        sent.count { |s| s[0] == :get } == 1 ? { status: 503, headers: { "Retry-After" => "0" } } : { status: 200, body: "{}" }
      end
      stub_request(:post, "#{BASE}/1/up").to_return do |req|
        record.(req)
        { status: 200, body: "{}" }
      end
      default = Fizzy::DefaultExecutor.new(config: @config, auth_strategy: DescribingAuth.new)
      c = client(default)

      begin
        c.post("/1/x.json", body: { "name" => "New" })
      rescue Fizzy::Error
        nil
      end
      c.get("/1/x.json")
      c.post_raw("/1/up", body: "abcdef", content_type: "image/png")
      # Handed straight to the default executor, with values of the
      # request's own rather than the SDK's defaults.
      own = { "Accept" => "application/vnd.app+json", "User-Agent" => "app/1.0", "Content-Type" => "image/png" }
      default.call(Fizzy::ExecutorRequest.new(method: "POST", url: "#{BASE}/1/up", headers: own,
        body: Fizzy::RequestBody.bytes("abcdef", content_type: "image/png")))
      default.call(Fizzy::ExecutorRequest.new(method: "GET", url: "#{BASE}/1/x.json", idempotent: true,
        headers: own.except("Content-Type")))

      ua = Fizzy::Http::USER_AGENT
      creds = [ [ "Bearer secret-token" ], [ "session_token=auth" ] ]
      assert_equal [
        [ :post, "/1/x.json", [ "application/json" ], [ ua ], [ "application/json" ] ] + creds,
        [ :get, "/1/x.json", [ "application/json" ], [ ua ], [] ] + creds,
        [ :get, "/1/x.json", [ "application/json" ], [ ua ], [] ] + creds,
        [ :post, "/1/up", [ "application/json" ], [ ua ], [ "image/png" ] ] + creds,
        [ :post, "/1/up", [ "application/vnd.app+json" ], [ "app/1.0" ], [ "image/png" ] ] + creds,
        [ :get, "/1/x.json", [ "application/vnd.app+json" ], [ "app/1.0" ], [] ] + creds
      ], sent
    end
  end

  # The default executor reports the URL it sent, so a relative Link resolves
  # against where configure moved the request, not where the SDK asked.
  def test_a_wrapped_default_executor_reports_the_url_configure_moved_the_send_to
    with_webmock do
      stub_request(:get, "#{BASE}/moved/boards.json")
        .to_return(status: 200, body: [ BOARD ].to_json,
          headers: JSON_HEADERS.merge("Link" => "<boards.json?page=2>; rel=\"next\""))
      stub_request(:get, %r{\A#{BASE}/(1|moved)/boards\.json\?page=2\z}).to_return(status: 200, body: "[]", headers: JSON_HEADERS)
      # Moves the first page only (Faraday holds a later page's query in params).
      mover = ->(req) { req.path = req.path.to_s.sub(%r{/1/boards\.json\z}, "/moved/boards.json") if req.params.empty? }
      default = default_executor
      wrapper = ->(request) { default.call(request.with(request_options: Fizzy::RequestOptions.new(configure: mover))) }

      client(wrapper).boards.list(account_id: "1").to_a

      assert_requested(:get, "#{BASE}/moved/boards.json", times: 1)
      assert_requested(:get, "#{BASE}/moved/boards.json?page=2", times: 1)
      assert_not_requested(:get, "#{BASE}/1/boards.json?page=2")
    end
  end

  # A non-idempotent request is sent once, whatever policy it carries: a
  # lost answer to a write must not repeat the write.
  def test_the_default_executor_sends_a_non_idempotent_request_once_whatever_its_policy
    with_webmock do
      stub_request(:post, "#{BASE}/1/x.json").to_return({ status: 503, headers: { "Retry-After" => "0" } }, { status: 200, body: "{}" })
      policy = Fizzy::RetryPolicy.for(retried: true, cap: 3)
      request = Fizzy::ExecutorRequest.new(method: "POST", url: "#{BASE}/1/x.json", idempotent: false,
        retry_policy: policy, body: Fizzy::RequestBody.bytes("{}", content_type: "application/json"))

      assert_equal 503, default_executor.call(request).status
      assert_requested(:post, "#{BASE}/1/x.json", times: 1)
    end
  end

  # A streamed body is retried as any idempotent request is when it can be
  # opened again; one that cannot (an IO that cannot seek back) is sent once.
  def test_the_default_executor_retries_an_idempotent_reopenable_stream
    with_webmock do
      bodies = []
      stub_request(:put, "#{BASE}/1/up").to_return do |req|
        bodies << req.body
        bodies.size == 1 ? { status: 503, headers: { "Retry-After" => "0" } } : { status: 200, body: "{}" }
      end
      opens = 0
      body = Fizzy::RequestBody.stream(length: 6) { opens += 1; StringIO.new("abcdef") }
      request = Fizzy::ExecutorRequest.new(method: "PUT", url: "#{BASE}/1/up", idempotent: true, body: body,
        headers: { "Content-Type" => "text/plain" })

      assert_equal 200, default_executor.call(request).status
      assert_equal %w[abcdef abcdef], bodies
      assert_equal 2, opens

      bodies.clear
      reader, writer = IO.pipe
      writer.write("abcdef")
      writer.close
      once = request.with(body: Fizzy::RequestBody.coerce(reader))
      assert_equal 503, default_executor.call(once).status
      assert_equal 1, bodies.size
    ensure
      reader&.close
    end
  end

  # A retried stream still answers an only-if-cached 504 once: that is the
  # cache's "nothing stored", never retried.
  def test_the_default_executor_answers_a_streamed_only_if_cached_504_once
    with_webmock do
      stub_request(:put, "#{BASE}/1/up").to_return(status: 504, body: "{}")
      body = Fizzy::RequestBody.stream(length: 6) { StringIO.new("abcdef") }
      request = Fizzy::ExecutorRequest.new(method: "PUT", url: "#{BASE}/1/up", idempotent: true, body: body,
        headers: { "Cache-Control" => "only-if-cached" })

      assert_equal 504, default_executor.call(request).status
      assert_requested(:put, "#{BASE}/1/up", times: 1)
    end
  end

  # The retry matrix the default stack has always had, pinned: every method
  # but POST retried on a 503, unless the operation says otherwise.
  def test_the_default_stack_retry_matrix
    with_webmock do
      c = Fizzy::Client.new(config: @config, token_provider: provider)
      cases = {
        [ :put, "/1/a" ] => [ -> { c.put("/1/a", body: {}) }, 2 ],
        [ :patch, "/1/b" ] => [ -> { c.patch("/1/b", body: {}) }, 2 ],
        [ :delete, "/1/c" ] => [ -> { c.delete("/1/c") }, 2 ],
        [ :delete, "/1/d" ] => [ -> { c.delete("/1/d", retryable: false) }, 1 ],
        [ :post, "/1/e" ] => [ -> { c.post("/1/e", body: {}) }, 1 ],
        [ :post, "/1/f" ] => [ -> { c.post("/1/f", body: {}, retryable: true) }, 2 ]
      }
      cases.each_key { |(verb, path)| stub_request(verb, "#{BASE}#{path}").to_return({ status: 503 }, { status: 200, body: "{}" }) }

      cases.each do |(verb, path), (call, times)|
        times == 1 ? assert_raises(Fizzy::APIError) { call.call } : call.call
        assert_requested(verb, "#{BASE}#{path}", times: times)
      end
    end
  end

  # --- write-redirect-not-followed, error-keeps-stored, redirected-read-whole -

  # Sends a request over Net::HTTP, which follows no redirect, as given: the
  # wire under StoringExecutor, independent of the SDK's own stack.
  class NetHttpExecutor
    def call(request)
      uri = URI(request.url)
      wire = Net::HTTPGenericRequest.new(request.method, !request.body.nil?, true, uri.request_uri)
      request.headers.each { |name, value| wire[name] = value }
      wire.body = request.body.data if request.body
      response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(wire) }
      Fizzy::ExecutorResponse.new(status: response.code.to_i, headers: response.to_hash.transform_values(&:first),
        body: response.body.to_s, url: request.url)
    end
  end

  # Follows every redirect its inner executor returns, writes included, with
  # the same method, headers and body: what a transport that hands back every
  # hop does to a PUT.
  class FollowsRedirects
    def initialize(inner)
      @inner = inner
    end

    def call(request)
      response = @inner.call(request)
      hops = 0
      while response.status.between?(300, 399) && hops < 5 && (location = location_of(response))
        hops += 1
        request = request.with(url: URI.join(request.url, location).to_s)
        response = @inner.call(request)
      end
      response
    end

    private

    def location_of(response)
      response.headers&.find { |name, _| name.to_s.casecmp?("Location") }&.last
    end
  end

  # An app executor with a store of its own, over Net::HTTP. A GET carrying
  # only-if-cached is answered from the store or misses; one carrying
  # no-cache goes to the origin; any other GET is answered from the store
  # when it holds the URL. What it stores is its mode's:
  # - :keeps_what_the_origin_sent keeps a 2xx or 3xx as sent; a 5xx leaves
  #   the entry alone;
  # - :stores_every_status (wrong) keeps whatever came back, a 5xx included;
  # - :drops_on_error (wrong) removes the entry on anything but a 2xx or 3xx;
  # - :keeps_redirects_as_200 (wrong) keeps a 3xx as a 200 with its empty body.
  class StoringExecutor
    def initialize(mode)
      @mode = mode
      @wire = NetHttpExecutor.new
      @store = {}
      @answered = []
      @mutex = Mutex.new
    end

    # How many requests for path the store answered.
    def store_answers(path)
      @mutex.synchronize { @answered.count(path) }
    end

    def call(request)
      directives = request.header("Cache-Control").to_s.split(",").map { |directive| directive.strip.downcase }
      get = request.method == "GET"
      hit = get && !directives.include?("no-cache") ? @mutex.synchronize { @store[request.url] } : nil
      if hit
        @mutex.synchronize { @answered << URI(request.url).path }
        hit
      elsif get && directives.include?("only-if-cached")
        raise Fizzy::Executor::CacheMiss
      else
        @wire.call(request).tap { |response| @mutex.synchronize { keep(request.url, response) } if get }
      end
    end

    private

    def keep(url, response)
      kept = response.status.between?(200, 399)
      case @mode
      when :keeps_what_the_origin_sent
        @store[url] = response if kept
      when :stores_every_status
        @store[url] = response
      when :drops_on_error
        kept ? @store[url] = response : @store.delete(url)
      when :keeps_redirects_as_200
        @store[url] = response.status.between?(300, 399) ? response.with(status: 200) : response if kept
      end
    end
  end

  NEW_STORE_CASES = %w[write-redirect-not-followed error-keeps-stored redirected-read-whole].freeze
  STORED_PATH = "/1/boards/#{Fizzy::ExecutorConformance::STORED_ID}".freeze
  REDIRECTED_PATH = "/1/boards/#{Fizzy::ExecutorConformance::REDIRECTED_ID}".freeze

  def test_an_executor_that_follows_a_writes_redirect_fails_write_redirect_not_followed
    executor = FollowsRedirects.new(default_executor)
    report = Fizzy::ExecutorConformance.run(executor, cases: %w[write-redirect-not-followed])
    message = report["write-redirect-not-followed"].message.to_s

    assert_match(/PUT answered 302 was followed: 1 request\(s\) reached its Location/, message)
    assert_match(/POST answered 307 was followed: 1 request\(s\) reached its Location/, message)
    assert_match(/client: the update's 302 was followed: 1 request\(s\) reached its Location/, message)
  end

  def test_an_executor_raising_the_sdks_api_error_for_a_writes_redirect_passes_write_redirect_not_followed
    inner = default_executor
    raising = lambda do |request|
      inner.call(request).tap do |response|
        if request.method != "GET" && response.status.between?(300, 399)
          error = Fizzy::APIError.from_status(response.status, "Redirect (HTTP #{response.status}) not followed")
          error.instance_variable_set(:@request_id, response.headers["X-Request-Id"])
          raise error
        end
      end
    end
    report = Fizzy::ExecutorConformance.run(raising, cases: %w[write-redirect-not-followed])

    assert report.passed?, report.to_s
  end

  # The 302 and 307 carry X-Request-Id req-302 and req-307: an executor that drops
  # it returns the 3xx without it, and the client's api_error carries no request id.
  def test_an_executor_that_strips_the_request_id_fails_write_redirect_not_followed
    inner = default_executor
    stripping = lambda do |request|
      inner.call(request).then do |response|
        response.with(headers: response.headers.to_h.reject { |name, _| name.to_s.casecmp?("X-Request-Id") })
      end
    end
    report = Fizzy::ExecutorConformance.run(stripping, cases: %w[write-redirect-not-followed])

    assert_equal [
      "PUT answered 302: the 302 came back with X-Request-Id nil, not \"req-302\"",
      "POST answered 307: the 307 came back with X-Request-Id nil, not \"req-307\"",
      "client: a board update answered 302 surfaced api_error 302 with request id nil, not \"req-302\""
    ].join("; "), report["write-redirect-not-followed"].message
  end

  # A wrapper raising the SDK's api_error for the 3xx without the request id fails too.
  def test_an_executor_raising_an_api_error_without_the_request_id_fails_write_redirect_not_followed
    inner = default_executor
    raising = lambda do |request|
      inner.call(request).tap do |response|
        if request.method != "GET" && response.status.between?(300, 399)
          raise Fizzy::APIError.from_status(response.status, "Redirect (HTTP #{response.status}) not followed")
        end
      end
    end
    report = Fizzy::ExecutorConformance.run(raising, cases: %w[write-redirect-not-followed])

    assert_match(/PUT answered 302: the api_error carried request id nil, not "req-302"/,
      report["write-redirect-not-followed"].message.to_s)
  end

  def test_an_executor_raising_another_error_for_a_writes_redirect_fails_write_redirect_not_followed
    inner = default_executor
    raising = lambda do |request|
      inner.call(request).tap do |response|
        raise IOError, "redirected" if request.method != "GET" && response.status.between?(300, 399)
      end
    end
    report = Fizzy::ExecutorConformance.run(raising, cases: %w[write-redirect-not-followed])

    assert_match(/PUT answered 302: executor raised IOError: redirected instead of returning the 302/,
      report["write-redirect-not-followed"].message.to_s)
    assert_match(/client: a board update answered 302 surfaced as IOError: redirected, not api_error 302/,
      report["write-redirect-not-followed"].message.to_s)
  end

  # A storing executor passes the cache cases from its store, not by missing:
  # the cache-only reads before and after each 5xx, and reads 2 and 3 of the
  # redirected read, are answered from it.
  def test_a_storing_executor_passes_from_its_store
    executor = StoringExecutor.new(:keeps_what_the_origin_sent)
    report = Fizzy::ExecutorConformance.run(executor, cases: NEW_STORE_CASES)

    assert report.passed?, report.to_s
    assert_equal 3, executor.store_answers(STORED_PATH), "the cache-only reads before and after each 5xx came from the store"
    assert_equal 2, executor.store_answers(REDIRECTED_PATH), "reads 2 and 3 were the stored 302"
  end

  def test_an_executor_that_stores_a_5xx_fails_error_keeps_stored
    report = Fizzy::ExecutorConformance.run(StoringExecutor.new(:stores_every_status), cases: %w[error-keeps-stored])

    assert_equal [
      "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy",
      "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy"
    ].join("; "), report["error-keeps-stored"].message
  end

  def test_an_executor_that_drops_its_entry_on_a_5xx_fails_error_keeps_stored
    report = Fizzy::ExecutorConformance.run(StoringExecutor.new(:drops_on_error), cases: %w[error-keeps-stored])

    assert_equal [
      "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone",
      "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone"
    ].join("; "), report["error-keeps-stored"].message
  end

  # Keeps the stored copy through each 5xx but answers a cache-only read
  # with it re-encoded: the same board, not the bytes the server sent.
  def test_an_executor_that_reencodes_its_stored_copy_fails_error_keeps_stored
    storing = StoringExecutor.new(:keeps_what_the_origin_sent)
    reencoding = lambda do |request|
      storing.call(request).then do |response|
        Fizzy::Http.only_if_cached?(request.header("Cache-Control")) \
          ? response.with(body: JSON.generate(JSON.parse(response.body))) \
          : response
      end
    end
    report = Fizzy::ExecutorConformance.run(reencoding, cases: %w[error-keeps-stored])
    stored = Fizzy::ExecutorConformance::STORED_BODY
    reencoded = JSON.generate(JSON.parse(stored))
    what = "Stored with body #{reencoded[0, 80].inspect} (#{reencoded.bytesize} bytes), " \
      "not the #{stored.bytesize} bytes the server sent"

    assert_equal [
      "the cache-only read after the first read came back as #{what}",
      "503: the cache-only read after it came back as #{what}, not the stored copy",
      "500: the cache-only read after it came back as #{what}, not the stored copy"
    ].join("; "), report["error-keeps-stored"].message
  end

  def test_an_executor_that_rewrites_the_reads_redirect_fails_redirected_read_whole
    inner = default_executor
    signed = Fizzy::ExecutorConformance::REDIRECTED_SIGNED_PATH
    [
      [ 302, ->(_origin) { "/elsewhere#{signed}" } ],
      [ 302, ->(_origin) { Fizzy::ExecutorConformance::REDIRECTED_TARGET_PATH } ],
      [ 302, ->(origin) { origin.sub("http://", "http://user@") + signed } ],
      [ 307, ->(_origin) { signed } ]
    ]
      .each do |status, location_for|
        sent = nil
        rewriting = lambda do |request|
          inner.call(request).then do |response|
            sent = location_for.call(request.url[%r{\Ahttp://[^/]+}])
            response.status == 302 ? response.with(status: status, headers: { "Location" => sent }) : response
          end
        end
        report = Fizzy::ExecutorConformance.run(rewriting, cases: %w[redirected-read-whole])

        assert_equal (1..3).map { |read|
          "read #{read}: returned #{status} with Location #{sent}, not the redirect the server sent"
        }.join("; "), report["redirected-read-whole"].message
      end
  end

  def test_a_redirect_with_no_body_reads_as_empty
    inner = default_executor
    bodiless = ->(request) { inner.call(request).then { |r| r.status.between?(300, 399) ? r.with(body: nil) : r } }
    report = Fizzy::ExecutorConformance.run(bodiless, cases: %w[write-redirect-not-followed redirected-read-whole])

    assert report.passed?, report.to_s
  end

  # An executor that follows a read's redirect (rule 4 lets it) passes, with
  # the target's body on every read.
  def test_an_executor_that_follows_the_reads_redirect_passes_redirected_read_whole
    report = Fizzy::ExecutorConformance.run(FollowsRedirects.new(default_executor), cases: %w[redirected-read-whole])

    assert report.passed?, report.to_s
  end

  def test_redirected_read_whole_executes_the_sdks_own_board_read
    seen = []
    inner = default_executor
    recording = ->(request) { seen << request; inner.call(request) }
    report = Fizzy::ExecutorConformance.run(recording, cases: %w[redirected-read-whole])

    assert report.passed?, report.to_s
    assert_equal 3, seen.size
    read = seen.first
    assert_equal "GetBoard", read.operation_id
    assert_equal "GET", read.method
    assert_equal REDIRECTED_PATH, URI(read.url).path
    assert read.idempotent
    assert_nil read.header("Cache-Control")
  end

  def test_an_executor_that_keeps_a_redirect_as_an_empty_200_fails_redirected_read_whole
    report = Fizzy::ExecutorConformance.run(StoringExecutor.new(:keeps_redirects_as_200), cases: %w[redirected-read-whole])

    assert_equal [
      "read 2: returned 200 with 0 bytes that are not the target; " \
      "a redirect's empty body kept as a 200 is handed to the caller as the answer",
      "read 3: returned 200 with 0 bytes that are not the target; " \
      "a redirect's empty body kept as a 200 is handed to the caller as the answer"
    ].join("; "), report["redirected-read-whole"].message
  end

  # The default executor keeps no store: it passes error-keeps-stored by
  # missing, each cache-only read reaching the server with only-if-cached
  # and answered 504.
  def test_the_default_executor_keeps_no_store_through_a_5xx
    executor = default_executor
    statuses = []
    recording = lambda do |request|
      executor.call(request).tap do |response|
        statuses << response.status if Fizzy::Http.only_if_cached?(request.header("Cache-Control"))
      end
    end
    report = Fizzy::ExecutorConformance.run(recording, cases: %w[error-keeps-stored])

    assert report.passed?, report.to_s
    assert_equal [ 504, 504, 504 ], statuses
  end

  # The storing executor behind an app's read-retry policy: an idempotent
  # request answered 5xx is resent up to three more times, after real waits
  # (0.1, 0.2, 0.4 s; Ktor's default waits 1, 2, 4 s plus jitter), the way
  # basecamp-sdk SPEC §13 rule 2 lets an executor resend. Counts attempts
  # and resends by path.
  class SlowRetrying
    WAITS = [ 0.1, 0.2, 0.4 ].freeze

    def initialize(inner)
      @inner = inner
      @attempts = Hash.new(0)
      @resends = Hash.new(0)
      @mutex = Mutex.new
    end

    def attempts(path) = @mutex.synchronize { @attempts[path] }

    def resends(path) = @mutex.synchronize { @resends[path] }

    def call(request)
      WAITS.reduce(attempt(request, @attempts)) do |response, wait|
        if request.idempotent && response.status.between?(500, 599)
          sleep wait
          attempt(request, @attempts, @resends)
        else
          response
        end
      end
    end

    private

    def attempt(request, *counts)
      path = URI(request.url).path
      @mutex.synchronize { counts.each { |count| count[path] += 1 } }
      @inner.call(request)
    end
  end

  def full_suite_failures(executor)
    Fizzy::ExecutorConformance.run(executor).results.reject(&:passed).map(&:name)
  end

  def test_a_storing_executor_that_retries_a_5xx_read_passes_what_it_passes_bare
    bare_failures = full_suite_failures(StoringExecutor.new(:keeps_what_the_origin_sent))
    storing = StoringExecutor.new(:keeps_what_the_origin_sent)
    retrying = SlowRetrying.new(storing)
    report = Fizzy::ExecutorConformance.run(retrying)

    refute_includes bare_failures, "error-keeps-stored"
    assert_equal bare_failures, report.results.reject(&:passed).map(&:name), report.to_s
    assert report["error-keeps-stored"].passed, report["error-keeps-stored"].message
    assert_equal 3, storing.store_answers(STORED_PATH), "the cache-only reads before and after each 5xx hit the store"
    assert_operator retrying.attempts(STORED_PATH), :>=, 9, "1 first read + 4 for the 503 + 4 for the 500"
    assert_equal 6, retrying.resends(STORED_PATH), "3 resends of the 503 read and 3 of the 500 read"
  end

  def test_a_wrong_storing_executor_that_retries_a_5xx_read_still_fails_error_keeps_stored_as_bare
    %i[stores_every_status drops_on_error].each do |mode|
      bare, retried = [ StoringExecutor.new(mode), SlowRetrying.new(StoringExecutor.new(mode)) ].map do |executor|
        Fizzy::ExecutorConformance.run(executor, cases: %w[error-keeps-stored])
      end

      refute retried["error-keeps-stored"].passed, mode.to_s
      assert_equal bare["error-keeps-stored"].message, retried["error-keeps-stored"].message, mode.to_s
    end
  end

  def test_a_case_outlasting_its_budget_fails_with_the_timeout
    report = Fizzy::ExecutorConformance \
      .run(SlowRetrying.new(StoringExecutor.new(:keeps_what_the_origin_sent)), cases: %w[error-keeps-stored],
        case_timeout: 0.5)

    assert_equal 60, Fizzy::ExecutorConformance::DEFAULT_CASE_TIMEOUT
    assert_equal "did not finish within 0.5s", report["error-keeps-stored"].message
  end
end
