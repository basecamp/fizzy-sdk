# frozen_string_literal: true

require_relative "test_helper"

# Shared fixture for the walk and page-read tests: an Http whose Faraday runs
# against host-anchored stubs (each stub names its full URL, so a request to
# any other host raises Stubs::NotFound), with hooks that record every request
# and every on_paginate call.
module PageReadFixture
  BASE = "https://fizzy.do"

  def setup
    @stubs = Faraday::Adapter::Test::Stubs.new
    @requests = []
    @paginated = []
    requests = @requests
    paginated = @paginated
    @hooks = Class.new do
      include Fizzy::Hooks
      define_method(:on_request_start) { |info| requests << info.url }
      define_method(:on_paginate) { |url, page| paginated << [ url, page ] }
    end.new
  end

  private

  def build_http(max_pages: 10_000, max_retries: 3, base_url: BASE)
    config = Fizzy::Config.new(base_url: base_url, max_pages: max_pages, max_retries: max_retries, base_delay: 0.0, max_jitter: 0.0)
    http = Fizzy::Http.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("token"), hooks: @hooks)
    stubs = @stubs
    http.instance_variable_set(:@faraday, Faraday.new(url: base_url) { |f|
      f.request :json
      f.response :raise_error
      f.adapter :test, stubs
    })
    http
  end

  def json_page(items, link: nil, headers: {})
    response_headers = { "Content-Type" => "application/json" }.merge(headers)
    response_headers["Link"] = %(<#{link}>; rel="next") if link
    [ 200, response_headers, JSON.generate(items) ]
  end
end

# Pins the walk's behaviour, so the refactor that shares its first request and
# Link resolution with the page read cannot move it.
class FizzyPaginateWalkTest < Minitest::Test
  include PageReadFixture

  def test_params_go_on_the_first_request_only
    queries = []
    @stubs.get("#{BASE}/1/cards.json") do |env|
      queries << env.params
      env.params["page"] ? json_page([ { "id" => 2 } ]) : json_page([ { "id" => 1 } ], link: "/1/cards.json?page=2")
    end

    items = build_http.paginate("/1/cards.json", params: { "q" => "x" }).to_a

    assert_equal [ 1, 2 ], items.map { |i| i["id"] }
    assert_equal [ { "q" => "x" }, { "page" => "2" } ], queries
  end

  def test_stops_after_max_pages_requests
    @stubs.get("#{BASE}/1/boards.json") { |env| json_page([ { "id" => env.params["page"].to_i } ], link: "/1/boards.json?page=#{env.params["page"].to_i + 1}") }

    items = build_http(max_pages: 3).paginate("/1/boards.json").to_a

    assert_equal 3, items.length
    assert_equal 3, @requests.length
  end

  def test_cross_origin_link_on_the_last_permitted_page_still_raises
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ], link: "https://evil.example.com/1/boards.json?page=2") }

    assert_raises(Fizzy::APIError) { build_http(max_pages: 1).paginate("/1/boards.json").to_a }
    assert_equal 1, @requests.length
  end

  def test_relative_link_resolves_against_the_request_url
    @stubs.get("#{BASE}/1/boards.json") do |env|
      env.params["page"] ? json_page([ { "id" => 2 } ]) : json_page([ { "id" => 1 } ], link: "boards.json?page=2")
    end

    assert_equal [ 1, 2 ], build_http.paginate("/1/boards.json").map { |i| i["id"] }
    assert_equal [ "#{BASE}/1/boards.json", "#{BASE}/1/boards.json?page=2" ], @requests
  end

  def test_on_paginate_fires_for_every_page
    @stubs.get("#{BASE}/1/boards.json") do |env|
      env.params["page"] ? json_page([]) : json_page([ { "id" => 1 } ], link: "/1/boards.json?page=2")
    end

    build_http.paginate("/1/boards.json").to_a

    assert_equal [ [ "#{BASE}/1/boards.json", 1 ], [ "#{BASE}/1/boards.json?page=2", 2 ] ], @paginated
  end

  def test_enumerator_sends_nothing_until_iterated
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ]) }

    enum = build_http.paginate("/1/boards.json")
    assert_empty @requests

    assert_equal [ { "id" => 1 } ], enum.to_a
    assert_equal 1, @requests.length
  end
end

class FizzyPageReadTest < Minitest::Test
  include PageReadFixture

  def test_first_page_reads_items_next_and_no_total_count_with_one_request
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 }, { "id" => 2 } ], link: "/1/boards.json?page=2") }

    page = build_http.read_page("/1/boards.json")

    assert_equal [ { "id" => 1 }, { "id" => 2 } ], page.items
    assert_equal "#{BASE}/1/boards.json?page=2", page.next
    assert page.has_next?
    assert_nil page.total_count
    assert_equal [ "#{BASE}/1/boards.json" ], @requests
  end

  def test_first_page_sends_the_walks_params
    seen = nil
    @stubs.get("#{BASE}/1/cards.json") do |env|
      seen = env.params
      json_page([])
    end

    build_http.read_page("/1/cards.json", params: { "q" => "x" })

    assert_equal({ "q" => "x" }, seen)
  end

  def test_total_count_is_read_when_present
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ], headers: { "X-Total-Count" => "42" }) }

    assert_equal 42, build_http.read_page("/1/boards.json").total_count
  end

  def test_total_count_tolerates_surrounding_whitespace_and_zero
    @stubs.get("#{BASE}/1/boards.json") { json_page([], headers: { "X-Total-Count" => " 0 " }) }

    assert_equal 0, build_http.read_page("/1/boards.json").total_count
  end

  def test_malformed_total_count_is_nil
    [ "-1", "0x2A", "4_2", "42abc", "" ].each do |raw|
      stubs = Faraday::Adapter::Test::Stubs.new
      @stubs = stubs
      stubs.get("#{BASE}/1/boards.json") { json_page([], headers: { "X-Total-Count" => raw }) }

      assert_nil build_http.read_page("/1/boards.json").total_count, "X-Total-Count #{raw.inspect}"
    end
  end

  def test_last_page_has_no_next
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ]) }

    page = build_http.read_page("/1/boards.json")

    assert_nil page.next
    refute page.has_next?
  end

  def test_relative_next_link_resolves_against_the_request_url
    @stubs.get("#{BASE}/1/boards.json") { json_page([], link: "boards.json?page=2") }

    assert_equal "#{BASE}/1/boards.json?page=2", build_http.read_page("/1/boards.json").next
  end

  def test_following_a_continuation_sends_exactly_one_request_to_that_url
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 3 } ]) }

    page = build_http.read_page("/1/boards.json", params: { "q" => "ignored" },
      continuation: "#{BASE}/1/boards.json?page=7")

    assert_equal [ { "id" => 3 } ], page.items
    assert_equal [ "#{BASE}/1/boards.json?page=7" ], @requests
  end

  # Step 2c: a continuation is followed only on the path this call builds.
  def test_a_continuation_on_another_path_is_a_usage_error_before_any_request
    http = build_http
    {
      "another operation" => "#{BASE}/1/cards.json?page=2",
      "another list" => "#{BASE}/1/boards/archive.json?page=2",
      "another account" => "#{BASE}/2/boards.json?page=2",
      "a path prefix" => "#{BASE}/api/1/boards.json?page=2",
      "a trailing slash" => "#{BASE}/1/boards.json/?page=2",
      "an encoded twin" => "#{BASE}/1/boards%2Ejson?page=2",
      "no path" => "#{BASE}?page=2"
    }.each do |what, continuation|
      error = assert_raises(Fizzy::UsageError, what) { http.read_page("/1/boards.json", continuation: continuation) }
      assert_equal "usage", error.code
      refute_includes error.message, "boards", "#{what} echoed in #{error.message.inspect}"
    end

    assert_empty @requests
  end

  def test_a_base_url_path_prefix_or_trailing_slash_follows_its_own_continuation
    [ "https://fizzy.do/api", "https://fizzy.do/api/" ].each do |base_url|
      @stubs = Faraday::Adapter::Test::Stubs.new
      @requests.clear
      @stubs.get("https://fizzy.do/api/1/boards.json") do |env|
        env.params["page"] ? json_page([ { "id" => 2 } ]) : json_page([ { "id" => 1 } ], link: "boards.json?page=2")
      end
      http = build_http(base_url: base_url)

      first = http.read_page("/1/boards.json")
      second = http.read_page("/1/boards.json", continuation: first.next)

      assert_equal "https://fizzy.do/api/1/boards.json?page=2", first.next, base_url
      assert_equal [ { "id" => 2 } ], second.items, base_url
      assert_equal [ "https://fizzy.do/api/1/boards.json", "https://fizzy.do/api/1/boards.json?page=2" ], @requests
      assert_raises(Fizzy::UsageError, base_url) { http.read_page("/1/boards.json", continuation: "https://fizzy.do/1/boards.json?page=2") }
    end
  end

  def test_continuation_keeps_its_own_query_and_drops_params
    seen = nil
    @stubs.get("#{BASE}/1/cards.json") do |env|
      seen = env.params
      json_page([])
    end

    build_http.read_page("/1/cards.json", params: { "q" => "x" }, continuation: "#{BASE}/1/cards.json?page=2&q=y")

    assert_equal({ "page" => "2", "q" => "y" }, seen)
  end

  def test_cross_origin_next_link_is_refused
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ], link: "https://evil.example.com/1/boards.json?page=2") }

    error = assert_raises(Fizzy::APIError) { build_http.read_page("/1/boards.json") }

    assert_match(/\ACross-origin pagination link rejected/, error.message)
    assert_equal 1, @requests.length
  end

  # The server chooses the Link: the refusal names its origin, never its path or query,
  # nor the requested URL's path.
  def test_cross_origin_next_link_refusal_names_origins_only
    @stubs.get("#{BASE}/1/boards.json") do
      json_page([ { "id" => 1 } ], link: "https://evil.example.com/link-path-marker/boards.json?cursor=link-query-marker")
    end

    error = assert_raises(Fizzy::APIError) { build_http.read_page("/1/boards.json") }

    assert_includes error.message, "https://evil.example.com"
    assert_includes error.message, BASE
    %w[link-path-marker link-query-marker boards.json].each { |marker| refute_includes error.message, marker }
  end

  def test_bad_continuations_are_usage_errors_before_any_request
    http = build_http
    [
      "https://evil.example.com/1/boards.json?page=2",
      "/1/boards.json?page=2",
      "fizzy.do/1/boards.json?page=2",
      "https://fizzy.do:8443/1/boards.json?page=2",
      "http://fizzy.do/1/boards.json?page=2",
      "HTTPS://fizzy.do/1/boards.json?page=2",
      "https:/1/boards.json",
      "https://fizzy.do/ bad",
      " "
    ].each do |continuation|
      error = assert_raises(Fizzy::UsageError, continuation.inspect) do
        http.read_page("/1/boards.json", continuation: continuation)
      end
      assert_equal "usage", error.code
      refute_includes error.message, "boards.json", "#{continuation.inspect} echoed in #{error.message.inspect}"
    end

    assert_raises(Fizzy::UsageError) { http.read_page("/1/boards.json", continuation: 42) }
    assert_empty @requests
  end

  def test_an_absolute_first_page_path_is_a_usage_error_before_any_request
    http = build_http
    [
      "https://evil.example.com/1/boards.json?token=secret",
      "HTTPS://evil.example.com/1/boards.json?token=secret",
      "http://localhost/1/boards.json?token=secret",
      "#{BASE}/1/boards.json?token=secret"
    ].each do |path|
      error = assert_raises(Fizzy::UsageError, path.inspect) { http.read_page(path) }
      assert_equal "usage", error.code
      refute_includes error.message, "token=secret"
    end

    assert_empty @requests
  end

  def test_a_cross_origin_refusal_names_only_the_origin
    error = assert_raises(Fizzy::UsageError) do
      build_http.read_page("/1/boards.json", continuation: "https://evil.example.com:8443/1/boards.json?token=secret")
    end
    assert_includes error.message, "https://evil.example.com:8443"
    refute_includes error.message, "token=secret"
  end

  def test_empty_continuation_reads_the_first_page
    @stubs.get("#{BASE}/1/boards.json") { json_page([ { "id" => 1 } ]) }

    page = build_http.read_page("/1/boards.json", continuation: "")

    assert_equal [ { "id" => 1 } ], page.items
    assert_equal [ "#{BASE}/1/boards.json" ], @requests
  end

  def test_a_page_read_never_fires_on_paginate
    @stubs.get("#{BASE}/1/boards.json") { json_page([], link: "/1/boards.json?page=2") }
    @stubs.get("#{BASE}/1/boards.json?page=2") { json_page([]) }
    http = build_http

    first = http.read_page("/1/boards.json")
    http.read_page("/1/boards.json", continuation: first.next)

    assert_equal 2, @requests.length
    assert_empty @paginated
  end

  def test_a_page_read_gets_the_get_retry_policy
    calls = 0
    @stubs.get("#{BASE}/1/boards.json") do
      calls += 1
      calls == 1 ? [ 503, {}, "" ] : json_page([ { "id" => 1 } ])
    end

    assert_equal 1, build_http(max_retries: 3).read_page("/1/boards.json").size
    assert_equal 2, calls
  end
end

class FizzyPageTest < Minitest::Test
  def test_page_is_frozen_with_frozen_items
    items = [ { "id" => 1 } ]
    page = Fizzy::Page.new(items: items, next_continuation: "https://fizzy.do/x?page=2", total_count: nil)

    assert_predicate page, :frozen?
    assert_predicate page.items, :frozen?
    assert_predicate page.next, :frozen?
    items << { "id" => 2 }
    assert_equal 1, page.size
    assert_raises(FrozenError) { page.items << { "id" => 3 } }
  end

  def test_page_is_enumerable_and_truthy_when_empty
    page = Fizzy::Page.new(items: [], next_continuation: nil, total_count: nil)

    assert page
    assert_equal [], page.to_a
    refute page.has_next?
    refute_respond_to page, :empty?
  end
end

# The generated sibling, through the public client: the walking operation's
# hooks, one request, Fizzy::Page from the public entry point.
class FizzyGeneratedPageSiblingTest < Minitest::Test
  include PageReadFixture

  def test_list_page_reports_the_walking_operation_and_sends_one_request
    ops = []
    @hooks.define_singleton_method(:on_operation_start) { |info| ops << [ info.service, info.operation ] }
    @stubs.get("#{BASE}/999/boards.json") { json_page([ { "id" => "1" } ], link: "/999/boards.json?page=2") }
    client = Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE), token_provider: Fizzy::StaticTokenProvider.new("t"), hooks: @hooks)
    client.instance_variable_set(:@http, build_http)

    page = client.boards.list_page(account_id: "999")

    assert_instance_of Fizzy::Page, page
    assert_equal "#{BASE}/999/boards.json?page=2", page.next
    assert_equal [ [ "boards", "ListBoards" ] ], ops
    assert_equal 1, @requests.length
  end

  def test_a_continuation_for_another_column_is_refused_before_any_request
    error = assert_raises(Fizzy::UsageError) do
      generated_client.cards.list_column_cards_page(account_id: "999", board_id: "b1", column_id: "c1",
        continuation: "#{BASE}/999/boards/b1/columns/c2/cards.json?page=2")
    end

    assert_equal "usage", error.code
    assert_empty @requests
  end

  def test_a_continuation_for_the_same_column_is_followed
    @stubs.get("#{BASE}/999/boards/b1/columns/c1/cards.json") { json_page([ { "id" => "1" } ]) }

    page = generated_client.cards.list_column_cards_page(account_id: "999", board_id: "b1", column_id: "c1",
      continuation: "#{BASE}/999/boards/b1/columns/c1/cards.json?page=3")

    assert_equal 1, page.size
    assert_equal [ "#{BASE}/999/boards/b1/columns/c1/cards.json?page=3" ], @requests
  end

  def test_a_search_page_resumes_from_a_continuation_without_q
    seen = nil
    @stubs.get("#{BASE}/999/search.json") do |env|
      seen = env.params
      json_page([])
    end

    generated_client.cards.search_cards_page(account_id: "999", continuation: "#{BASE}/999/search.json?q=bug&page=2")

    assert_equal({ "q" => "bug", "page" => "2" }, seen)
    assert_equal 1, @requests.length
  end

  def test_a_search_page_without_a_continuation_still_needs_q
    [ nil, "" ].each do |continuation|
      error = assert_raises(Fizzy::UsageError, continuation.inspect) do
        generated_client.cards.search_cards_page(account_id: "999", continuation: continuation)
      end
      assert_equal "usage", error.code
      assert_includes error.message, "q"
    end

    assert_empty @requests
  end

  def test_search_keeps_q_required_on_the_walk_only
    walk = generated_client.cards.method(:search_cards).parameters
    sibling = generated_client.cards.method(:search_cards_page).parameters

    assert_includes walk, [ :keyreq, :q ]
    assert_includes sibling, [ :key, :q ]
    assert_includes sibling, [ :keyreq, :account_id ]
  end

  def test_siblings_exist_only_for_link_paginated_operations
    client = Fizzy.client(access_token: "t")

    assert_respond_to client.cards, :list_column_cards_page
    assert_respond_to client.webhooks, :list_webhook_deliveries_page
    assert_respond_to client.webhooks, :list_page
    refute_respond_to client.webhooks, :get_page
    refute_respond_to client.boards, :list_board_accesses_page
    refute client.cards.method(:list_page).parameters.any? { |_, name| name == :max_items }
  end

  private

  def generated_client
    @generated_client ||= Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE), token_provider: Fizzy::StaticTokenProvider.new("t"),
      hooks: @hooks).tap { |client| client.instance_variable_set(:@http, build_http) }
  end
end
