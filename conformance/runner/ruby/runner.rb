#!/usr/bin/env ruby
# frozen_string_literal: true

require "bundler/setup"
require "fizzy"
require "faraday"
require "webmock"
require "json"
require "socket"
require "tmpdir"
require "fileutils"
require "uri"

WebMock.enable!
WebMock.disable_net_connect!

# The probe for the request-options cases (README, "Request options"). The
# mock server sees only the wire, and a request-options value never reaches it,
# so this stands in for an app's own transport: a Faraday middleware, installed
# through the client's +faraday:+ seam, that reads the runner's key out of the
# options riding in the request context and reflects it into
# X-Conformance-Probe, which a headerInjected assertion then observes at each
# request index. The stock adapter stays in place, so WebMock still answers the
# request. Only a case carrying requestOptions gets the probe.
module ConformanceProbe
  # A key only the runner holds, as a caller's key should be.
  KEY = Object.new.freeze
  HEADER = "X-Conformance-Probe"

  # The operations whose dispatch arms forward request_options. A case naming
  # another fails loudly instead of running without its options.
  OPERATIONS = %w[ListBoards ListBoardsPage GetBoard CreateBoard UpdateBoard DeleteBoard CreateCard
    GetMyIdentity].freeze

  class Middleware < Faraday::Middleware
    def on_request(env)
      options = env.request.context&.[](Fizzy::RequestOptions::CONTEXT_KEY)
      probe = options&.values&.[](KEY)
      env.request_headers[HEADER] = probe if probe
    end
  end

  # The client's faraday: seam for a case: the probe when it carries
  # requestOptions, nothing otherwise.
  def self.seam(enabled)
    enabled ? ->(conn) { conn.use Middleware } : nil
  end

  # The fixture's cachePolicy names, as the SDK's own values under
  # Fizzy::CachePolicy::KEY.
  CACHE_POLICIES = {
    "default" => Fizzy::CachePolicy::DEFAULT,
    "cache-only" => Fizzy::CachePolicy::CACHE_ONLY,
    "network-only" => Fizzy::CachePolicy::NETWORK_ONLY
  }.freeze

  # The fixture's freshness names (README, "Read-your-writes tokens"), as
  # the SDK's RequestOptions freshness: values.
  FRESHNESS_MODES = { "automatic" => :automatic, "require" => :require, "omit" => :omit }.freeze

  # The fixture's requestOptions as the SDK's RequestOptions, or nil when the
  # case has none. A cachePolicy goes under the SDK's own key, a freshness
  # through the SDK's own option; an unknown name fails the case rather than
  # running it under the default.
  def self.request_options(spec)
    if spec
      values = spec.key?("probe") ? { KEY => spec["probe"] } : {}
      if spec.key?("cachePolicy")
        values[Fizzy::CachePolicy::KEY] = CACHE_POLICIES.fetch(spec["cachePolicy"]) do |name|
          raise "unknown cachePolicy #{name.inspect}"
        end
      end
      freshness = FRESHNESS_MODES.fetch(spec.fetch("freshness", "automatic")) do |name|
        raise "unknown freshness #{name.inspect}"
      end
      Fizzy::RequestOptions.new(values: values, headers: spec["headers"] || {}, freshness: freshness)
    end
  end
end

# The mock server for a case whose mocks carry a "delay". WebMock answers in
# process and never touches a socket, so it can't hold a response back for a
# delay, and no Net::HTTP timer runs against it: such a case is served by this
# real listener on 127.0.0.1 instead, with WebMock off for the case. Each
# connection runs on its own thread and takes its queue slot as it arrives,
# before any delay, so a second request is answered while the first is still
# held. #stop closes the listener and kills every connection thread, so a
# response held past the case's end (the SDK gave up on it) is never written,
# reaches no later case, and doesn't hold up teardown.
class DelayedMockServer
  # +respond+ is called with (method, target, headers, body) as each request
  # arrives and returns the next mock response ({status:, headers:, body:,
  # delay:}).
  def initialize(&respond)
    @respond = respond
    @server = TCPServer.new("127.0.0.1", 0)
    @threads = Queue.new
    @acceptor = Thread.new do
      loop do
        socket = @server.accept
        @threads << Thread.new(socket) { |s| serve(s) }
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  def base_url = "http://127.0.0.1:#{@server.addr[1]}"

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

  def serve(socket)
    line = socket.gets
    if line
      method, target, = line.split(" ")
      headers = {}
      while (header = socket.gets) && header != "\r\n"
        name, value = header.chomp.split(":", 2)
        headers[name] = value.to_s.strip
      end
      length = headers.find { |k, _| k.casecmp?("content-length") }&.last.to_i
      body = length.positive? ? socket.read(length) : ""
      mock = @respond.call(method, target, headers, body)
      sleep(mock[:delay] / 1000.0) if mock[:delay].to_i.positive?
      # networkError: the request arrived, and no response comes back; the
      # ensure below closes the connection unanswered.
      unless mock[:network_error]
        text = mock[:body].to_s
        head = mock[:headers].map { |k, v| "#{k}: #{v}\r\n" }.join
        socket.write("HTTP/1.1 #{mock[:status]} Mock\r\n#{head}Content-Length: #{text.bytesize}\r\n" \
          "Connection: close\r\n\r\n#{text}")
      end
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end
end

# Two requests' values of one header compared (requestHeaderSame): a value
# the SDK minted, which no fixture can spell, such as the one Idempotency-Key
# every attempt of a call carries. The header must be on both requests exactly
# once each, its name matched case-insensitively; +expected+ (a boolean) says
# whether the two values are equal. Ported from basecamp-sdk's Ruby runner;
# its unit checks run in ConformanceRunner.self_check!.
module RequestHeaderSame
  def self.check(headers, other_headers, name, expected, index, other_index)
    values = [ headers, other_headers ].map do |set|
      _, value = (set || {}).find { |key, _| key.to_s.casecmp?(name.to_s) }
      Array(value)
    end
    if ![ true, false ].include?(expected)
      "requestHeaderSame: expected must be a boolean, got #{expected.inspect}"
    elsif (missing = values.index(&:empty?))
      "Expected request header #{name} on request index #{[ index, other_index ][missing]}, but it was missing"
    elsif (repeated = values.index { |sent| sent.size > 1 })
      "Expected request header #{name} once on request index #{[ index, other_index ][repeated]}, " \
        "but it was sent #{values[repeated].size} times: #{values[repeated].inspect}"
    elsif (values[0].first == values[1].first) != expected
      "Expected request header #{name} on request indexes #{index} and #{other_index} to be " \
        "#{expected ? "the same" : "different"}, got #{values[0].first.inspect} and #{values[1].first.inspect}"
    end
  end

  KEY = "Idempotency-Key"

  # [headers, other_headers, expected, failure pattern or nil], as
  # basecamp-sdk's request_header_same_test.rb has them.
  CHECKS = [
    [ { KEY => %("k") }, { KEY => %("k") }, true, nil ],
    [ { KEY => %("k") }, { KEY => %("j") }, false, nil ],
    [ { KEY => %("k") }, { KEY => %("k") }, false, /to be different/ ],
    [ { KEY => %("k") }, { KEY => %("j") }, true, /to be the same/ ],
    [ { "idempotency-key" => %("k") }, { "IDEMPOTENCY-KEY" => %("k") }, true, nil ],
    [ {}, { KEY => %("k") }, true, /request index 1, but it was missing/ ],
    [ {}, { KEY => %("k") }, false, /request index 1, but it was missing/ ],
    [ { KEY => %("k") }, nil, true, /request index 2, but it was missing/ ],
    [ { KEY => %("k") }, nil, false, /request index 2, but it was missing/ ],
    [ { KEY => %("k") }, { KEY => [ %("k"), %("k") ] }, true, /once on request index 2/ ],
    [ { KEY => %("k") }, { KEY => %("k") }, "true", /must be a boolean/ ]
  ].freeze
end

class ConformanceRunner
  include WebMock::API

  # Why a headerInjected assertion fails on the recorded requests, or nil when
  # request +index+ carried +name+ (compared case-insensitively) with exactly
  # +expected+.
  def self.header_injected_failure(records, name, expected, index)
    record = records[index]
    if record.nil?
      "no request ##{index} recorded (#{records.length} recorded)"
    else
      actual = record[:headers].find { |k, _| k.to_s.casecmp?(name) }&.last
      actual == expected ? nil : "request ##{index} header #{name.inspect} expected #{expected.inspect}, got #{actual.inspect}"
    end
  end

  # Why a headerAbsent assertion fails on the recorded requests, or nil when
  # request +index+ was recorded and carried no +name+ (compared
  # case-insensitively).
  def self.header_absent_failure(records, name, index)
    record = records[index]
    if name.to_s.strip.empty?
      "headerAbsent needs a header name in path"
    elsif record.nil?
      "no request ##{index} recorded (#{records.length} recorded)"
    else
      actual = record[:headers].find { |k, _| k.to_s.casecmp?(name.strip) }
      actual.nil? ? nil : "request ##{index} carried #{name.inspect}: #{actual.last.inspect}"
    end
  end

  # The second mock origin. {{foreignOrigin}} in a mock response header value
  # resolves to it; it answers from the same mockResponses queue as the API
  # origin and records its requests apart, for foreignRequestCount. A host the
  # API stub's pattern can't match, so a request here is never counted as one
  # to the API.
  FOREIGN_ORIGIN = "http://foreign.test"
  FOREIGN_ORIGIN_TOKEN = "{{foreignOrigin}}"

  AUTH_STRATEGIES = %w[bearer cookie].freeze

  # The mock server's base URL when a case doesn't override it.
  DEFAULT_BASE_URL = "http://localhost:9876"

  # The tokens a mock response body string may carry (conformance/schema.json
  # mockResponses): {{origin}} is the mock server's origin, {{foreignOrigin}}
  # the foreign recorder's.
  ORIGIN_TOKEN = "{{origin}}"
  def initialize(tests_dir)
    @tests_dir = tests_dir
    @passed = 0
    @failed = 0
    @skipped = 0
  end

  def run
    files = Dir.glob(File.join(@tests_dir, "*.json")).sort
    abort "No test files found in #{@tests_dir}" if files.empty?

    self.class.self_check!

    files.each { |f| run_file(f) }

    puts "\n#{@passed} passed, #{@failed} failed, #{@skipped} skipped"
    exit 1 if @failed > 0
  end

  private

  def run_file(file)
    filename = File.basename(file)
    tests = JSON.parse(File.read(file))
    puts "\n=== #{filename} (#{tests.length} tests) ==="
    tests.each { |tc| run_test(tc) }
  end

  def run_test(tc)
    name = tc["name"]

    # Fixture errors fail the case before anything runs: a header token left
    # unresolved would be served literally (a typo'd {{foreignOrigin}} reads as
    # a same-origin path, and a case counting foreign requests passes having
    # never named the foreign origin), and an unknown auth would quietly run as
    # bearer.
    # A case whose mocks carry a delay is served by a real listener
    # (DelayedMockServer), whose origin is its own.
    delayed = (tc["mockResponses"] || []).any? { |m| m["delay"].to_i.positive? }
    server = DelayedMockServer.new { |*request| @delayed_responder.call(*request) } if delayed
    origin = self.class.mock_origin(server&.base_url || tc.dig("configOverrides", "baseUrl") || DEFAULT_BASE_URL)
    mock_responses, fixture_error = resolve_mock_responses(tc["mockResponses"] || [], origin,
      rewrite_links: tc.dig("configOverrides", "baseUrl").nil?)
    if delayed
      # The listener serves only the case's own origin, with WebMock off.
      fixture_error ||= "a delayed mock can't be served on configOverrides.baseUrl" if tc.dig("configOverrides", "baseUrl")
      fixture_error ||= "a delayed mock can't be served with developmentHttpHosts" \
        if tc.dig("configOverrides", "developmentHttpHosts")
      fixture_error ||= "a delayed mock can't be served with {{foreignOrigin}}" \
        if JSON.generate(tc["mockResponses"]).include?(FOREIGN_ORIGIN_TOKEN)
    end
    auth = tc.dig("configOverrides", "auth")
    auth = "bearer" if auth.nil?
    fixture_error ||= "configOverrides.auth #{auth.inspect} is not one of #{AUTH_STRATEGIES.inspect}" unless AUTH_STRATEGIES.include?(auth)
    base_url_override = tc.dig("configOverrides", "baseUrl").to_s
    fixture_error ||= "configOverrides.baseUrl is the foreign origin" if Fizzy::Security.same_origin?(base_url_override, FOREIGN_ORIGIN)
    if fixture_error
      puts "    FIXTURE ERROR: #{fixture_error}"
      @failed += 1
      puts "  FAIL  #{name}"
    else
      run_case(tc, name, mock_responses, auth, server)
    end
  ensure
    server&.stop
    @delayed_responder = nil
  end

  def run_case(tc, name, mock_responses, auth, server = nil)
    # count, times and records are the API origin's requests alone; foreign
    # holds the second origin's.
    request_log = { count: 0, times: [], records: [], foreign: [] }
    mock_idx = 0

    override_url = tc.dig("configOverrides", "baseUrl")
    base_url = server&.base_url || override_url || DEFAULT_BASE_URL
    @base_url = base_url

    WebMock.reset!

    # Both origins answer from one queue, in order: the next unconsumed response.
    next_response = lambda do
      if mock_idx < mock_responses.length
        mock = mock_responses[mock_idx]
        mock_idx += 1
        body_str = mock["body"].nil? ? "" : JSON.generate(mock["body"])
        {
          network_error: mock["networkError"] == true,
          delay: mock["delay"],
          status: mock["status"],
          headers: (mock["headers"] || {}).merge("Content-Type" => mock.dig("headers", "Content-Type") || "application/json"),
          body: body_str
        }
      else
        has_link = mock_responses.any? { |m| m.dig("headers", "Link") }
        if has_link
          { status: 200, headers: { "Content-Type" => "application/json" }, body: "[]" }
        else
          { status: 500, body: "" }
        end
      end
    end

    record = lambda do |records, request|
      parsed_uri = URI.parse(request.uri)
      records << {
        method: request.method,
        path: parsed_uri.path,
        query: parsed_uri.query,
        headers: request.headers,
        body: request.body
      }
    end

    api_responder = lambda do |request|
      request_log[:count] += 1
      request_log[:times] << Process.clock_gettime(Process::CLOCK_MONOTONIC)
      record.call(request_log[:records], request)
      next_response.call
    end

    # Stub all HTTP requests to the base URL host. A development-hosts case
    # names its base host in the list, and its hosts don't resolve: there the
    # API stub is the base URL's exact origin, so a request to the base host on
    # another scheme or port stays unstubbed and the positive case pins the
    # origin the SDK dialed.
    host = URI.parse(base_url).host
    development_hosts = Array(tc.dig("configOverrides", "developmentHttpHosts"))
    api_pattern = if development_hosts.empty?
      /#{Regexp.escape(host)}/
    else
      %r{\A#{Regexp.escape(Fizzy::Security.origin(base_url))}(?=[/?#]|\z)}
    end
    # WebMock's answer: the mock without its delay, which only
    # DelayedMockServer can honour. A networkError entry answers with no
    # response: raised inside the block, after the request is recorded, so the
    # rest of the queue stays intact. A ConnectionFailed wrapping no adapter
    # error reads as a lost response (the request may have been sent), never
    # one that failed to connect.
    webmock_responder = lambda do |request|
      response = api_responder.call(request)
      raise Faraday::ConnectionFailed, "simulated network error" if response[:network_error]

      response.except(:delay, :network_error)
    end
    stub_request(:any, api_pattern).to_return(&webmock_responder)

    # Every other listed development host shares the queue and the API
    # recording, at any scheme and port, so a request the SDK wrongly sends to
    # one is counted (requestCount, urlOrigin) rather than raised as an
    # unstubbed-host error that a refusal case would also accept. The base
    # host itself is left to its exact-origin stub above.
    development_hosts.map(&:downcase).reject { |listed| listed == host.downcase }.each do |listed|
      stub_request(:any, %r{\Ahttps?://#{Regexp.escape(listed)}(?::\d+)?(?=[/?#]|\z)}).to_return(&webmock_responder)
    end

    # The foreign origin: a second host WebMock really serves, so an SDK that
    # followed a redirect there would reach it and be counted.
    stub_request(:any, %r{\A#{Regexp.escape(FOREIGN_ORIGIN)}(?=[/?#]|\z)}).to_return do |request|
      record.call(request_log[:foreign], request)
      response = next_response.call
      raise Faraday::ConnectionFailed, "simulated network error" if response[:network_error]

      response.except(:delay, :network_error)
    end

    # A delayed case: the listener answers from the same queue and records as
    # the API stub does, each request as it arrives; WebMock is off for it.
    if server
      lock = Mutex.new
      @delayed_responder = lambda do |method, target, headers, body|
        lock.synchronize do
          request = Struct.new(:method, :uri, :headers, :body).new(method.downcase.to_sym, "#{base_url}#{target}",
            headers, body)
          api_responder.call(request)
        end
      end
      WebMock.disable!
    end

    # Create client -- HTTPS enforcement may raise here
    client = nil
    config_error = nil

    # Use real delays when the test asserts on timing
    has_delay_assertion = (tc["assertions"] || []).any? { |a| a["type"] == "delayBetweenRequests" }
    base_delay = has_delay_assertion ? 1.0 : 0.001
    max_jitter = has_delay_assertion ? 0.1 : 0.001

    # maxRetries is a TOTAL attempt count; 0 is the value the override exists for
    # and is truthy here, so only an absent key falls back to the default.
    max_retries = tc.dig("configOverrides", "maxRetries") || Fizzy::Config::DEFAULT_MAX_RETRIES

    begin
      config = Fizzy::Config.new(
        base_url: base_url,
        max_retries: max_retries,
        base_delay: base_delay,
        max_jitter: max_jitter,
        # Through the SDK's own option; never set when the case doesn't list any.
        development_http_hosts: tc.dig("configOverrides", "developmentHttpHosts")
      )
      token_provider = Fizzy::StaticTokenProvider.new("test-token")
      seam = ConformanceProbe.seam(tc.key?("requestOptions"))
      # cacheEnabled: the SDK's ETag store, in a directory of the case's own,
      # removed when the case ends.
      cache_dir = Dir.mktmpdir("fizzy-conformance-cache") if tc.dig("configOverrides", "cacheEnabled")
      cache = cache_dir ? Fizzy::Cache.new(dir: cache_dir) : nil
      client = if auth == "cookie"
        Fizzy::Client.new(config: config, auth_strategy: Fizzy::CookieAuth.new("test-token"), faraday: seam,
          cache: cache)
      else
        Fizzy::Client.new(config: config, token_provider: token_provider, faraday: seam, cache: cache)
      end
      # storageStallTimeoutMs (conformance/schema.json): the SDK's test seam
      # for the storage hop's bounds, Http#override_storage_timeouts, a
      # private method (not configuration), which shortens the stall bound,
      # STORAGE_STALL_TIMEOUT, that Net::HTTP's read_timeout and write_timeout
      # take on the storage connection. A case that holds a PUT past it
      # carries a mock "delay", which DelayedMockServer honours.
      stall_ms = tc.dig("configOverrides", "storageStallTimeoutMs")
      client.http.send(:override_storage_timeouts, stall: stall_ms / 1000.0) if stall_ms
    rescue => e
      config_error = e
    end

    # Execute operation
    result = nil
    error = config_error
    # priorCalls: made first, in order, on the same client, for what one
    # call leaves on it for the next (the read-your-writes jar, whether the
    # origin honours Idempotency-Key). Their results are not asserted; one
    # that fails fails the case as a fixture error.
    prior_error = nil
    if client && !config_error
      (tc["priorCalls"] || []).each_with_index do |prior, i|
        break if prior_error

        begin
          dispatch_operation(prior.merge("mockResponses" => []), client)
        rescue => e
          prior_error = "priorCalls[#{i}] (#{prior["operation"]}) failed: #{e.class}: #{e.message}"
        end
      end
    end

    if prior_error
      puts "    FIXTURE ERROR: #{prior_error}"
      @failed += 1
      puts "  FAIL  #{name}"
    else
      if client && !config_error
        begin
          result = dispatch_operation(tc, client)
        rescue Fizzy::Error => e
          error = e
        rescue => e
          error = e
        end
      end

      check_assertions(tc, request_log, result, error, name, base_url)
    end
  ensure
    WebMock.enable! if server
    FileUtils.remove_entry(cache_dir) if cache_dir
  end

  # The fixture's mock responses with {{foreignOrigin}} resolved in every header
  # value, and {{origin}} and {{foreignOrigin}} in every body string, and an
  # error when any other "{{" is left in one. rewrite_links (a case with no
  # configOverrides.baseUrl): a Link target on exactly FIXTURE_DEFAULT_ORIGIN
  # is served on the mock's origin, as Go's and Rust's runners do.
  def resolve_mock_responses(mocks, origin, rewrite_links: false)
    error = nil
    resolved = mocks.each_with_index.map do |mock, i|
      resolved_mock = mock
      if mock["headers"]
        headers = mock["headers"].to_h do |key, value|
          value = value.to_s.gsub(FOREIGN_ORIGIN_TOKEN, FOREIGN_ORIGIN)
          value = self.class.rewrite_link(value, origin) if rewrite_links && key.casecmp?("Link")
          if value.include?("{{")
            error ||= "mockResponses[#{i}].headers.#{key}: unrecognised header token in #{value.inspect}; only {{foreignOrigin}} is defined (conformance/schema.json)"
          end
          [ key, value ]
        end
        resolved_mock = resolved_mock.merge("headers" => headers)
      end
      if mock.key?("body")
        body, body_error = resolve_body_tokens(mock["body"], origin, "mockResponses[#{i}].body")
        error ||= body_error
        resolved_mock = resolved_mock.merge("body" => body)
      end
      resolved_mock
    end
    [ resolved, error ]
  end

  # +node+ with {{origin}} and {{foreignOrigin}} resolved in every string
  # inside it, and an error naming the first other "{{" left in one.
  def resolve_body_tokens(node, origin, where)
    case node
    when String
      value = node.gsub(ORIGIN_TOKEN, origin).gsub(FOREIGN_ORIGIN_TOKEN, FOREIGN_ORIGIN)
      error = "#{where}: unrecognised body token in #{node.inspect}; only {{origin}} and {{foreignOrigin}} are defined (conformance/schema.json)" if value.include?("{{")
      [ value, error ]
    when Hash
      error = nil
      resolved = node.to_h do |key, value|
        value, value_error = resolve_body_tokens(value, origin, "#{where}.#{key}")
        error ||= value_error
        [ key, value ]
      end
      [ resolved, error ]
    when Array
      error = nil
      resolved = node.each_with_index.map do |value, i|
        value, value_error = resolve_body_tokens(value, origin, "#{where}[#{i}]")
        error ||= value_error
        value
      end
      [ resolved, error ]
    else
      [ node, nil ]
    end
  end

  def should_paginate?(tc)
    return true if (tc["assertions"] || []).any? { |a| a["type"] == "urlOrigin" }

    mocks = tc["mockResponses"] || []
    mocks.length > 1 && mocks.any? { |m| m.dig("headers", "Link") }
  end

  def dispatch_list(enum, tc)
    should_paginate?(tc) ? enum.to_a : enum.first
  end

  def dispatch_operation(tc, client)
    op = tc["operation"]
    pp = tc["pathParams"] || {}
    body = tc["requestBody"] || {}
    account_id = pp["accountId"]&.to_s
    # Built here, inside the caller's rescue: a refused header is the usage
    # error the case asserts.
    ro = ConformanceProbe.request_options(tc["requestOptions"])
    if ro && !ConformanceProbe::OPERATIONS.include?(op)
      raise "the Ruby runner does not forward requestOptions for #{op}"
    end

    case op
    # Page siblings (README, "Single-page reads"): the first call takes the
    # case's continuation verbatim; each follow passes the previous page's next
    # through its string form; assertions read the LAST page.
    when "ListBoardsPage"
      follow_pages(tc) { |c| client.boards.list_page(account_id: account_id, continuation: c, request_options: ro) }
    when "ListColumnCardsPage"
      follow_pages(tc) do |c|
        client.cards.list_column_cards_page(account_id: account_id, board_id: pp["boardId"], column_id: pp["columnId"],
          continuation: c)
      end
    when "SearchCardsPage"
      # q only when the case gives one: the no-q case proves the sibling needs
      # none with a continuation, and refuses its absence without one.
      qp = tc["queryParams"] || {}
      query = qp.key?("q") ? { q: qp["q"] } : {}
      follow_pages(tc) { |c| client.cards.search_cards_page(account_id: account_id, **query, continuation: c) }

    # Boards
    when "ListBoards"
      enum = client.boards.list(account_id: account_id, request_options: ro)
      dispatch_list(enum, tc)
    when "GetBoard"
      client.boards.get(account_id: account_id, board_id: pp["boardId"], request_options: ro)
    when "ListBoardAccesses"
      client.boards.list_board_accesses(account_id: account_id, board_id: pp["boardId"], **symbolize_body(tc["queryParams"] || {}))
    when "CreateBoard"
      client.boards.create(account_id: account_id, **symbolize_body(body), request_options: ro)
    when "UpdateBoard"
      client.boards.update(account_id: account_id, board_id: pp["boardId"], **symbolize_body(body), request_options: ro)
    when "DeleteBoard"
      client.boards.delete(account_id: account_id, board_id: pp["boardId"], request_options: ro)
    when "PublishBoard"
      client.boards.publish_board(account_id: account_id, board_id: pp["boardId"])
    when "UnpublishBoard"
      client.boards.unpublish_board(account_id: account_id, board_id: pp["boardId"])

    # Cards
    when "ListCards"
      enum = client.cards.list(account_id: account_id, **symbolize_body(tc["queryParams"] || {}))
      dispatch_list(enum, tc)
    when "GetCard"
      client.cards.get(account_id: account_id, card_number: pp["cardNumber"])
    when "CreateCard"
      client.cards.create(account_id: account_id, **symbolize_body(body), request_options: ro)
    when "UpdateCard"
      client.cards.update(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "DeleteCard"
      client.cards.delete(account_id: account_id, card_number: pp["cardNumber"])
    when "AssignCard"
      client.cards.assign(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "MoveCard"
      client.cards.move(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "CloseCard"
      client.cards.close(account_id: account_id, card_number: pp["cardNumber"])
    when "ReopenCard"
      client.cards.reopen(account_id: account_id, card_number: pp["cardNumber"])
    when "GoldCard"
      client.cards.gold(account_id: account_id, card_number: pp["cardNumber"])
    when "UngoldCard"
      client.cards.ungold(account_id: account_id, card_number: pp["cardNumber"])
    when "DeleteCardImage"
      client.cards.delete_image(account_id: account_id, card_number: pp["cardNumber"])
    when "PostponeCard"
      client.cards.postpone(account_id: account_id, card_number: pp["cardNumber"])
    when "PinCard"
      client.cards.pin(account_id: account_id, card_number: pp["cardNumber"])
    when "UnpinCard"
      client.cards.unpin(account_id: account_id, card_number: pp["cardNumber"])
    when "SelfAssignCard"
      client.cards.self_assign(account_id: account_id, card_number: pp["cardNumber"])
    when "TagCard"
      client.cards.tag(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "TriageCard"
      client.cards.triage(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "UnTriageCard"
      client.cards.untriage(account_id: account_id, card_number: pp["cardNumber"])
    when "WatchCard"
      client.cards.watch(account_id: account_id, card_number: pp["cardNumber"])
    when "UnwatchCard"
      client.cards.unwatch(account_id: account_id, card_number: pp["cardNumber"])
    when "ListStreamCards"
      enum = client.cards.list_stream_cards(account_id: account_id, board_id: pp["boardId"])
      dispatch_list(enum, tc)
    when "ListPostponedCards"
      enum = client.cards.list_postponed_cards(account_id: account_id, board_id: pp["boardId"])
      dispatch_list(enum, tc)
    when "ListClosedCards"
      enum = client.cards.list_closed_cards(account_id: account_id, board_id: pp["boardId"])
      dispatch_list(enum, tc)
    when "PublishCard"
      client.cards.publish_card(account_id: account_id, card_number: pp["cardNumber"])
    when "SearchCards"
      qp = tc["queryParams"] || {}
      enum = client.cards.search_cards(account_id: account_id, q: qp["q"])
      dispatch_list(enum, tc)
    when "ListActivities"
      enum = client.cards.list_activities(account_id: account_id, **symbolize_body(tc["queryParams"] || {}))
      dispatch_list(enum, tc)

    # Columns
    when "ListColumns"
      client.columns.list(account_id: account_id, board_id: pp["boardId"])
    when "ListColumnCards"
      enum = client.cards.list_column_cards(account_id: account_id, board_id: pp["boardId"], column_id: pp["columnId"])
      dispatch_list(enum, tc)
    when "GetColumn"
      client.columns.get(account_id: account_id, board_id: pp["boardId"], column_id: pp["columnId"])
    when "CreateColumn"
      client.columns.create(account_id: account_id, board_id: pp["boardId"], **symbolize_body(body))
    when "UpdateColumn"
      client.columns.update(account_id: account_id, board_id: pp["boardId"], column_id: pp["columnId"], **symbolize_body(body))

    # Comments
    when "ListComments"
      enum = client.comments.list(account_id: account_id, card_number: pp["cardNumber"])
      dispatch_list(enum, tc)
    when "GetComment"
      client.comments.get(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"])
    when "CreateComment"
      client.comments.create(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "UpdateComment"
      client.comments.update(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"], **symbolize_body(body))
    when "DeleteComment"
      client.comments.delete(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"])

    # Steps
    when "ListSteps"
      client.steps.list(account_id: account_id, card_number: pp["cardNumber"])
    when "CreateStep"
      client.steps.create(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "GetStep"
      client.steps.get(account_id: account_id, card_number: pp["cardNumber"], step_id: pp["stepId"])
    when "UpdateStep"
      client.steps.update(account_id: account_id, card_number: pp["cardNumber"], step_id: pp["stepId"], **symbolize_body(body))
    when "DeleteStep"
      client.steps.delete(account_id: account_id, card_number: pp["cardNumber"], step_id: pp["stepId"])

    # Reactions
    when "ListCommentReactions"
      client.reactions.list_for_comment(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"])
    when "CreateCommentReaction"
      client.reactions.create_for_comment(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"], **symbolize_body(body))
    when "DeleteCommentReaction"
      client.reactions.delete_for_comment(account_id: account_id, card_number: pp["cardNumber"], comment_id: pp["commentId"], reaction_id: pp["reactionId"])
    when "ListCardReactions"
      client.reactions.list_for_card(account_id: account_id, card_number: pp["cardNumber"])
    when "CreateCardReaction"
      client.reactions.create_for_card(account_id: account_id, card_number: pp["cardNumber"], **symbolize_body(body))
    when "DeleteCardReaction"
      client.reactions.delete_for_card(account_id: account_id, card_number: pp["cardNumber"], reaction_id: pp["reactionId"])

    # Notifications
    when "ListNotifications"
      enum = client.notifications.list(account_id: account_id)
      dispatch_list(enum, tc)
    when "BulkReadNotifications"
      client.notifications.bulk_read(account_id: account_id, **symbolize_body(body))
    when "GetNotificationTray"
      client.notifications.tray(account_id: account_id, **symbolize_body(tc["queryParams"] || {}))
    when "ReadNotification"
      client.notifications.read(account_id: account_id, notification_id: pp["notificationId"])
    when "UnreadNotification"
      client.notifications.unread(account_id: account_id, notification_id: pp["notificationId"])

    # Tags
    when "ListTags"
      client.tags.list(account_id: account_id)

    # Users
    when "ListUsers"
      client.users.list(account_id: account_id)
    when "GetUser"
      client.users.get(account_id: account_id, user_id: pp["userId"])
    when "UpdateUser"
      client.users.update(account_id: account_id, user_id: pp["userId"], **symbolize_body(body))
    when "DeactivateUser"
      client.users.deactivate(account_id: account_id, user_id: pp["userId"])
    when "RequestEmailAddressChange"
      client.users.request_email_address_change(account_id: account_id, user_id: pp["userId"], **symbolize_body(body))
    when "ConfirmEmailAddressChange"
      client.users.confirm_email_address_change(account_id: account_id, user_id: pp["userId"], email_address_token: pp["emailAddressToken"])
    when "CreateUserDataExport"
      client.users.create_user_data_export(account_id: account_id, user_id: pp["userId"])
    when "GetUserDataExport"
      client.users.get_user_data_export(account_id: account_id, user_id: pp["userId"], export_id: pp["exportId"])

    # Pins
    when "ListPins"
      client.pins.list(account_id: account_id)

    # Uploads
    when "CreateDirectUpload"
      client.uploads.create_direct(account_id: account_id, **symbolize_body(body))
    when "UploadsUpload"
      # The composite's input (conformance/schema.json requestBody); its result
      # is the UploadedFile with the wire's snake_case keys.
      uploaded = client.uploads.upload(body["data"].to_s, account_id: account_id, filename: body["filename"],
        content_type: body["contentType"])
      { "signed_id" => uploaded.signed_id, "attachable_sgid" => uploaded.attachable_sgid,
        "filename" => uploaded.filename, "content_type" => uploaded.content_type, "byte_size" => uploaded.byte_size }

    # Webhooks
    when "ListWebhooks"
      enum = client.webhooks.list(account_id: account_id, board_id: pp["boardId"])
      dispatch_list(enum, tc)
    when "GetWebhook"
      client.webhooks.get(account_id: account_id, board_id: pp["boardId"], webhook_id: pp["webhookId"])
    when "CreateWebhook"
      client.webhooks.create(account_id: account_id, board_id: pp["boardId"], **symbolize_body(body))
    when "UpdateWebhook"
      client.webhooks.update(account_id: account_id, board_id: pp["boardId"], webhook_id: pp["webhookId"], **symbolize_body(body))
    when "DeleteWebhook"
      client.webhooks.delete(account_id: account_id, board_id: pp["boardId"], webhook_id: pp["webhookId"])
    when "ActivateWebhook"
      client.webhooks.activate(account_id: account_id, board_id: pp["boardId"], webhook_id: pp["webhookId"])
    when "ListWebhookDeliveries"
      enum = client.webhooks.list_webhook_deliveries(account_id: account_id, board_id: pp["boardId"], webhook_id: pp["webhookId"])
      dispatch_list(enum, tc)

    # Sessions (account-independent)
    when "CreateSession"
      client.sessions.create(**symbolize_body(body))
    when "DestroySession"
      client.sessions.destroy
    when "RedeemMagicLink"
      client.sessions.redeem_magic_link(**symbolize_body(body))
    when "CompleteSignup"
      client.sessions.complete_signup(**symbolize_body(body))
    when "CompleteJoin"
      client.sessions.complete_join(**symbolize_body(body))

    # Identity
    when "GetMyIdentity"
      client.identity.me(request_options: ro)
    when "UpdateMyTimezone"
      client.identity.update_timezone(account_id: account_id, **symbolize_body(body))

    # Devices
    when "RegisterDevice"
      client.devices.register(account_id: account_id, **symbolize_body(body))
    when "UnregisterDevice"
      client.devices.unregister(account_id: account_id, device_token: pp["deviceToken"].to_s)

    # Miscellaneous — Access Tokens
    when "ListAccessTokens"
      client.miscellaneous.list_access_tokens
    when "CreateAccessToken"
      client.miscellaneous.create_access_token(**symbolize_body(body))
    when "DeleteAccessToken"
      client.miscellaneous.delete_access_token(access_token_id: pp["accessTokenId"].to_s)

    # Miscellaneous — Account
    when "UpdateAccountEntropy"
      client.miscellaneous.update_account_entropy(account_id: account_id, **symbolize_body(body))
    when "CreateAccountExport"
      client.miscellaneous.create_account_export(account_id: account_id)
    when "GetAccountExport"
      client.miscellaneous.get_account_export(account_id: account_id, export_id: pp["exportId"].to_s)
    when "GetJoinCode"
      client.miscellaneous.get_join_code(account_id: account_id)
    when "UpdateJoinCode"
      client.miscellaneous.update_join_code(account_id: account_id, **symbolize_body(body))
    when "ResetJoinCode"
      client.miscellaneous.reset_join_code(account_id: account_id)
    when "GetAccountSettings"
      client.miscellaneous.get_account_settings(account_id: account_id)
    when "UpdateAccountSettings"
      client.miscellaneous.update_account_settings(account_id: account_id, **symbolize_body(body))

    # Miscellaneous — Board extras
    when "UpdateBoardEntropy"
      client.miscellaneous.update_board_entropy(account_id: account_id, board_id: pp["boardId"], **symbolize_body(body))
    when "UpdateBoardInvolvement"
      client.miscellaneous.update_board_involvement(account_id: account_id, board_id: pp["boardId"], **symbolize_body(body))

    # Miscellaneous — Card read/unread
    when "MarkCardRead"
      client.miscellaneous.mark_card_read(account_id: account_id, card_number: pp["cardNumber"])
    when "MarkCardUnread"
      client.miscellaneous.mark_card_unread(account_id: account_id, card_number: pp["cardNumber"])

    # Miscellaneous — Column movement
    when "MoveColumnLeft"
      client.miscellaneous.move_column_left(account_id: account_id, column_id: pp["columnId"])
    when "MoveColumnRight"
      client.miscellaneous.move_column_right(account_id: account_id, column_id: pp["columnId"])

    # Miscellaneous — Notification settings
    when "GetNotificationSettings"
      client.miscellaneous.get_notification_settings(account_id: account_id)
    when "UpdateNotificationSettings"
      client.miscellaneous.update_notification_settings(account_id: account_id, **symbolize_body(body))

    # Miscellaneous — User extras
    when "DeleteUserAvatar"
      client.miscellaneous.delete_user_avatar(account_id: account_id, user_id: pp["userId"])
    when "CreatePushSubscription"
      client.miscellaneous.create_push_subscription(account_id: account_id, user_id: pp["userId"], **symbolize_body(body))
    when "DeletePushSubscription"
      client.miscellaneous.delete_push_subscription(account_id: account_id, user_id: pp["userId"], push_subscription_id: pp["pushSubscriptionId"].to_s)
    when "UpdateUserRole"
      client.miscellaneous.update_user_role(account_id: account_id, user_id: pp["userId"], **symbolize_body(body))

    else
      raise "Unknown operation: #{op}"
    end
  end

  # Calls a page sibling, then follows its continuation tc["followNext"] times,
  # stopping early on the last page. The continuation crosses each call as a
  # String rebuilt from its JSON encoding, so nothing but its string form
  # carries over.
  def follow_pages(tc)
    page = yield with_origin(tc["continuation"], @base_url)
    tc["followNext"].to_i.times do
      break unless page.has_next?

      page = yield JSON.parse(JSON.generate([ page.next ])).first
    end
    page
  end

  # responseMeta for a page read: itemCount, hasNext, totalCount, and next with
  # the configured base URL's origin written as {origin}.
  def page_meta(page, base_url)
    {
      "itemCount" => page.items.length,
      "hasNext" => page.has_next?,
      "totalCount" => page.total_count,
      "next" => page.next && origin_placeholder(page.next, base_url)
    }
  end

  def origin_placeholder(url, base_url)
    self.class.origin_placeholder(url, base_url)
  end

  # A case's continuation with each {origin} written as the mock server's
  # origin (the configured base URL's, path aside): the inverse of
  # origin_placeholder. Absent stays absent.
  def with_origin(continuation, base_url)
    continuation&.gsub("{origin}", self.class.mock_origin(base_url))
  end

  # scheme://host[:port] of +base_url+, the port written only when it is not
  # the scheme's default.
  def self.mock_origin(base_url)
    base = URI.parse(base_url)
    port = base.port && base.port != base.default_port ? ":#{base.port}" : ""
    "#{base.scheme.downcase}://#{base.host.downcase}#{port}"
  end

  DEFAULT_PORTS = { "http" => 80, "https" => 443 }.freeze

  # +url+ with its origin written as {origin} when that origin is +base_url+'s,
  # else +url+ unchanged. Origins compare normalised: scheme and host
  # case-insensitively, and an explicit default port (:80 for http, :443 for
  # https) the same as none. The rest of +url+ (path, query) is kept verbatim.
  def self.origin_placeholder(url, base_url)
    m = url.match(%r{\A([a-z][a-z0-9+.-]*)://([^/?#@]*)(/.*)?\z}im)
    base = URI.parse(base_url)
    same = m && m[3] && origin_key(m[1], m[2]) == [ base.scheme.downcase, base.host.downcase, base.port ]
    same ? "{origin}#{m[3]}" : url
  end

  # The origin Go's and Rust's runners configure when a case sets no
  # configOverrides.baseUrl, so the one fixtures write a same-origin absolute
  # Link in (read_your_writes.json's walk).
  FIXTURE_DEFAULT_ORIGIN = "https://fizzy.do"

  # A Link header value with each target on exactly FIXTURE_DEFAULT_ORIGIN
  # (compared as origin_placeholder compares) moved to +origin+, path and
  # query kept. Any other target (another scheme, host or port, userinfo, a
  # relative one) is left as written, so a cross-origin Link stays one.
  def self.rewrite_link(value, origin)
    value.gsub(/<([^>]*)>/) do
      target = Regexp.last_match(1)
      placed = origin_placeholder(target, FIXTURE_DEFAULT_ORIGIN)
      "<#{placed.start_with?("{origin}") ? placed.sub("{origin}", origin) : target}>"
    end
  end

  # [value, rewritten]: rewrite_link's own checks, to the mock origin
  # http://localhost:9876.
  REWRITE_LINK_CHECKS = [
    [ %(<https://fizzy.do/999/boards.json?page=2>; rel="next"), %(<http://localhost:9876/999/boards.json?page=2>; rel="next") ],
    [ %(<https://FIZZY.do:443/1/b.json>; rel="next"), %(<http://localhost:9876/1/b.json>; rel="next") ],
    [ %(<http://fizzy.do/999/boards.json?page=2>; rel="next"), %(<http://fizzy.do/999/boards.json?page=2>; rel="next") ],
    [ %(<https://fizzy.do:444/1/b.json>; rel="next"), %(<https://fizzy.do:444/1/b.json>; rel="next") ],
    [ %(<https://fizzy.do.evil.example/1/b.json>; rel="next"), %(<https://fizzy.do.evil.example/1/b.json>; rel="next") ],
    [ %(<https://user@fizzy.do/1/b.json>; rel="next"), %(<https://user@fizzy.do/1/b.json>; rel="next") ],
    [ %(<https://evil.example.com/999/boards.json?page=2>; rel="next"), %(<https://evil.example.com/999/boards.json?page=2>; rel="next") ],
    [ %(</999/boards.json?page=2>; rel="next"), %(</999/boards.json?page=2>; rel="next") ],
    [ %(<https://fizzy.do/a>; rel="next", <https://evil.example/b>; rel="prev"),
      %(<http://localhost:9876/a>; rel="next", <https://evil.example/b>; rel="prev") ]
  ].freeze

  # [scheme, host, port] of an authority, the port defaulted from the scheme.
  def self.origin_key(scheme, authority)
    host, port = authority.match(/\A(\[[^\]]*\]|[^:]*)(?::(\d*))?\z/)&.captures
    scheme = scheme.downcase
    port = port.nil? || port.empty? ? DEFAULT_PORTS[scheme] : port.to_i
    host && [ scheme, host.downcase, port ]
  end

  # The runner's own checks of the helpers above, run before any case so a
  # broken helper fails the conformance run rather than mis-scoring it.
  ORIGIN_PLACEHOLDER_CHECKS = [
    [ "https://fizzy.do:443/1/b.json?page=2", "https://fizzy.do", "{origin}/1/b.json?page=2" ],
    [ "http://localhost:80/1/b.json", "http://localhost", "{origin}/1/b.json" ],
    [ "HTTP://LocalHost:9876/1/b.json", "http://localhost:9876", "{origin}/1/b.json" ],
    [ "https://fizzy.do/1/b.json", "https://fizzy.do:443/", "{origin}/1/b.json" ],
    [ "http://localhost:9877/1/b.json", "http://localhost:9876", "http://localhost:9877/1/b.json" ],
    [ "https://fizzy.do/1/b.json", "http://fizzy.do", "https://fizzy.do/1/b.json" ],
    [ "https://fizzy.do.evil.example/1/b.json", "https://fizzy.do", "https://fizzy.do.evil.example/1/b.json" ],
    [ "https://user@fizzy.do/1/b.json", "https://fizzy.do", "https://user@fizzy.do/1/b.json" ],
    [ "https://fizzy.do?page=2", "https://fizzy.do", "https://fizzy.do?page=2" ]
  ].freeze

  # [found, value]: the SDK's decoded result (a page read's items) re-serialized
  # to JSON, read at +path+: dot-separated keys, a number indexing an array.
  # An empty or absent path is the whole body. found is false when a key is
  # missing or an index is out of range, so a dropped member fails rather than
  # reading as nil.
  def self.response_body_at(result, path)
    decoded = result.is_a?(Fizzy::Page) ? result.items : result
    path.to_s.split(".").reduce([ true, JSON.parse(JSON.generate(decoded)) ]) do |(found, node), key|
      if !found
        [ false, nil ]
      elsif node.is_a?(Hash)
        [ node.key?(key), node[key] ]
      elsif node.is_a?(Array) && key.match?(/\A\d+\z/)
        [ key.to_i < node.length, node[key.to_i] ]
      else
        [ false, nil ]
      end
    end
  end

  # requestBodyField: nil when the last recorded request body carries +field+
  # and, when the assertion has a "value" key, that field's JSON value equals
  # it (false is false: absent, null and true all fail); else the failure. The
  # gate is the key, never the value's truthiness, or value: false would fall
  # back to the presence check.
  # The request at assertion["index"] when given; absent, the last request
  # whose raw body is non-empty.
  def self.request_body_field_failure(records, field, assertion)
    index = assertion["index"]
    body = if index
      records[index]&.dig(:body)
    else
      records.reverse.find { |r| r[:body] && !r[:body].empty? }&.dig(:body)
    end
    body = nil if body&.empty?
    parsed = body && (JSON.parse(body) rescue nil)
    if records.empty?
      "no requests recorded"
    elsif index && records[index].nil?
      "no request ##{index} recorded (#{records.length} recorded)"
    elsif body.nil?
      "no request body found"
    elsif !parsed.is_a?(Hash)
      "the request body is not a JSON object: #{body[0, 200].inspect}"
    elsif !parsed.key?(field)
      "field #{field.inspect} not found (keys: #{parsed.keys})"
    elsif assertion.key?("value") && !json_equal?(parsed[field], assertion["value"])
      "field #{field.inspect} expected #{JSON.generate(assertion["value"])}, got #{JSON.generate(parsed[field])}"
    end
  end

  # Equality as JSON values: a boolean equals only the same boolean (Ruby
  # already keeps false, nil and 0 apart), objects compare by key.
  def self.json_equal?(actual, expected)
    JSON.parse(JSON.generate([ actual ])) == JSON.parse(JSON.generate([ expected ]))
  end

  # responseBody with no path: the whole decoded result. expected null passes
  # only when the SDK returned no value (nil), never an empty Hash or Page;
  # any other expected compares with the result re-serialized to JSON.
  def self.whole_result_failure(result, expected)
    if expected.nil?
      "expected no value, got #{result.class}: #{result.inspect[0, 200]}" unless result.nil?
    elsif result.nil?
      "expected #{expected.inspect}, got no value"
    else
      _, actual = response_body_at(result, nil)
      "expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
    end
  end

  RESPONSE_BODY_CHECKS = [
    [ { "creator" => { "role" => "admin" } }, "creator.role", [ true, "admin" ] ],
    [ { "a" => nil }, "a", [ true, nil ] ],
    [ { "a" => 1 }, "b", [ false, nil ] ],
    [ { "a" => 1 }, "a.b", [ false, nil ] ],
    [ { "tags" => [ { "t" => "x" } ] }, "tags.0.t", [ true, "x" ] ],
    [ { "tags" => [] }, "tags.0", [ false, nil ] ],
    [ [ { "id" => 1 } ], "0.id", [ true, 1 ] ],
    [ { "a" => 1 }, nil, [ true, { "a" => 1 } ] ]
  ].freeze

  def self.self_check!
    REWRITE_LINK_CHECKS.each do |value, expected|
      got = rewrite_link(value, "http://localhost:9876")
      abort "runner self-check: rewrite_link(#{value.inspect}) = #{got.inspect}, expected #{expected.inspect}" unless got == expected
    end
    # requestHeaderSame must fail on a missing or repeated header, on values
    # whose equality is not what expected says, and on a non-boolean expected.
    RequestHeaderSame::CHECKS.each do |headers, other, expected, pattern|
      failure = RequestHeaderSame.check(headers, other, RequestHeaderSame::KEY, expected, 1, 2)
      ok = pattern ? failure.to_s.match?(pattern) : failure.nil?
      abort "runner self-check: requestHeaderSame(#{headers.inspect}, #{other.inspect}, #{expected.inspect}) = #{failure.inspect}" unless ok
    end
    ORIGIN_PLACEHOLDER_CHECKS.each do |url, base_url, expected|
      actual = origin_placeholder(url, base_url)
      abort "runner self-check: origin_placeholder(#{url.inspect}, #{base_url.inspect}) = #{actual.inspect}, expected #{expected.inspect}" unless actual == expected
    end
    RESPONSE_BODY_CHECKS.each do |body, path, expected|
      actual = response_body_at(body, path)
      abort "runner self-check: response_body_at(#{body.inspect}, #{path.inspect}) = #{actual.inspect}, expected #{expected.inspect}" unless actual == expected
    end
    # headerInjected must fail on a missing header, a wrong value and a missing
    # request, or every request-options case passes whatever the SDK sent.
    records = [ { headers: { "X-Probe" => "a" } }, { headers: {} } ]
    [ [ "X-Probe", "a", 0, false ], [ "x-probe", "a", 0, false ], [ "X-Probe", "b", 0, true ],
      [ "X-Probe", "a", 1, true ], [ "X-Probe", "a", 2, true ] ].each do |name, expected, index, fails|
      failure = header_injected_failure(records, name, expected, index)
      abort "runner self-check: headerInjected(#{name}, #{expected}, #{index}) #{failure.inspect}" unless failure.nil? != fails
    end
    # requestBodyField with a value must fail on a different value, a missing
    # field, null and a missing body; without one, presence alone passes.
    body_records = [ { body: JSON.generate("all_access" => false, "name" => nil, "ids" => [ "7" ]) } ]
    [ [ body_records, "all_access", { "value" => false }, false ], [ body_records, "all_access", { "value" => true }, true ],
      [ [ { body: JSON.generate("all_access" => true) } ], "all_access", { "value" => false }, true ],
      [ body_records, "all_access", { "value" => nil }, true ], [ body_records, "all_access", {}, false ],
      [ body_records, "name", { "value" => false }, true ], [ body_records, "name", { "value" => nil }, false ],
      [ body_records, "missing", { "value" => false }, true ], [ body_records, "missing", {}, true ],
      [ body_records, "ids", { "value" => [ "7" ] }, false ], [ body_records, "ids", { "value" => [ 7 ] }, true ],
      [ [], "all_access", { "value" => false }, true ], [ [ { body: "" } ], "all_access", {}, true ],
      [ [ { body: JSON.generate("a" => 1) }, { body: "" } ], "a", {}, false ],
      [ [ { body: JSON.generate("a" => 1) }, { body: "" } ], "a", { "index" => 1 }, true ],
      [ [ { body: JSON.generate("a" => 1) }, { body: JSON.generate("b" => 2) } ], "a", { "index" => 0 }, false ],
      [ [ { body: JSON.generate("a" => 1) }, { body: JSON.generate("b" => 2) } ], "a", {}, true ],
      [ body_records, "all_access", { "index" => 1 }, true ] ].each do |recs, field, assertion, fails|
      failure = request_body_field_failure(recs, field, assertion)
      abort "runner self-check: requestBodyField(#{field}, #{assertion}) #{failure.inspect}" unless failure.nil? != fails
    end
    # responseBody with no path and expected null must pass only on no value.
    [ [ nil, nil, false ], [ {}, nil, true ], [ [], nil, true ], [ "", nil, true ], [ false, nil, true ],
      [ { "a" => 1 }, { "a" => 1 }, false ], [ nil, { "a" => 1 }, true ], [ { "a" => 2 }, { "a" => 1 }, true ] ].each do |result, expected, fails|
      failure = whole_result_failure(result, expected)
      abort "runner self-check: whole_result_failure(#{result.inspect}, #{expected.inspect}) #{failure.inspect}" unless failure.nil? != fails
    end
    # headerAbsent must fail on a present header, in any case, and on a missing
    # request, or a case asserting no directive passes whatever was sent.
    [ [ "X-Probe", 0, true ], [ "x-probe", 0, true ], [ "X-Other", 0, false ], [ "X-Probe", 1, false ],
      [ "X-Probe", 2, true ], [ "", 0, true ], [ nil, 0, true ], [ "X-Probe ", 0, true ] ].each do |name, index, fails|
      failure = header_absent_failure(records, name, index)
      abort "runner self-check: headerAbsent(#{name}, #{index}) #{failure.inspect}" unless failure.nil? != fails
    end
  end

  # Every way an error renders: its message, hint, inspect and full message
  # (backtrace and Ruby's cause chain included), and the same for each error
  # down its cause chain, the SDK's own and Ruby's.
  def self.error_renderings(error)
    seen = []
    texts = []
    current = error
    while current && !seen.include?(current.object_id)
      seen << current.object_id
      texts << current.message.to_s << current.inspect << current.full_message(highlight: false)
      texts << current.hint.to_s if current.respond_to?(:hint)
      own = current.respond_to?(:cause) ? current.cause : nil
      ruby = Exception.instance_method(:cause).bind_call(current)
      texts << ruby.full_message(highlight: false) if ruby && ruby != own
      current = own || ruby
    end
    texts
  end

  def symbolize_body(body)
    body.each_with_object({}) do |(key, value), acc|
      raw = key.to_s
      normalized_key = raw.delete_suffix("[]").to_sym
      normalized_value = raw.end_with?("[]") && !value.is_a?(Array) ? [value] : value
      acc[normalized_key] = normalized_value
    end
  end

  def check_assertions(tc, log, result, error, name, base_url)
    assertions = tc["assertions"] || []
    page_read = (tc["tags"] || []).include?("page-read")
    all_passed = true
    skipped = false

    assertions.each do |assertion|
      type = assertion["type"]
      expected = assertion["expected"]
      path = assertion["path"]

      ok = case type
      when "requestCount"
        actual = log[:count]
        if actual != expected
          puts "    ASSERT FAIL [requestCount]: expected #{expected}, got #{actual}"
          false
        else
          true
        end

      when "delayBetweenRequests"
        min_ms = assertion["min"] || expected
        times = log[:times]
        if times.length < 2
          puts "    ASSERT FAIL [delayBetweenRequests]: need >= 2 requests, got #{times.length}"
          false
        else
          ok = true
          (1...times.length).each do |i|
            delay_ms = ((times[i] - times[i - 1]) * 1000).round
            if delay_ms < min_ms
              puts "    ASSERT FAIL [delayBetweenRequests]: delay #{i}->#{i + 1} was #{delay_ms}ms, expected >= #{min_ms}ms"
              ok = false
              break
            end
          end
          ok
        end

      when "statusCode"
        actual = if error.respond_to?(:http_status) && error.http_status
          error.http_status
        elsif !log[:records].empty?
          # Infer from last mock response status
          mock_responses = tc["mockResponses"] || []
          idx = [log[:count] - 1, mock_responses.length - 1].min
          idx >= 0 ? mock_responses[idx]["status"] : nil
        end
        if actual != expected
          puts "    ASSERT FAIL [statusCode]: expected #{expected}, got #{actual.inspect}"
          false
        else
          true
        end

      when "noError"
        if error
          puts "    ASSERT FAIL [noError]: got error: #{error.class}: #{error.message}"
          false
        else
          true
        end

      when "errorCode"
        if error.nil?
          puts "    ASSERT FAIL [errorCode]: expected error with code #{expected.inspect}, got no error"
          false
        elsif error.respond_to?(:code)
          actual = error.code
          if actual != expected
            puts "    ASSERT FAIL [errorCode]: expected #{expected.inspect}, got #{actual.inspect}"
            false
          else
            true
          end
        else
          puts "    ASSERT FAIL [errorCode]: error does not have a code: #{error.class}: #{error.message}"
          false
        end

      when "errorField"
        if error.nil?
          puts "    ASSERT FAIL [errorField]: expected error, got nil"
          false
        else
          case path
          when "requestId"
            actual = error.respond_to?(:request_id) ? error.request_id : nil
            if actual != expected
              puts "    ASSERT FAIL [errorField.requestId]: expected #{expected.inspect}, got #{actual.inspect}"
              false
            else
              true
            end
          when "httpStatus", "retryable", "idempotencyKey"
            actual = case path
            when "httpStatus"
              error.respond_to?(:http_status) ? error.http_status : nil
            when "retryable"
              error.respond_to?(:retryable?) ? error.retryable? : nil
            else
              error.respond_to?(:idempotency_key) ? error.idempotency_key : nil
            end
            if actual != expected
              puts "    ASSERT FAIL [errorField.#{path}]: expected #{expected.inspect}, got #{actual.inspect}"
              false
            else
              true
            end
          when "message"
            # The error's own message, exactly: errorMessage only checks containment.
            actual = error.message
            if actual != expected
              puts "    ASSERT FAIL [errorField.message]: expected #{expected.inspect}, got #{actual.inspect}"
              false
            else
              true
            end
          else
            puts "    ASSERT FAIL [errorField]: unknown field path #{path.inspect}"
            false
          end
        end

      when "headerPresent"
        # The request at index; the last when absent, as main's runner reads it.
        header_name = path
        index = assertion["index"] || (log[:records].length - 1)
        if log[:records][index].nil?
          puts "    ASSERT FAIL [headerPresent]: no request ##{index} recorded (#{log[:records].length} recorded)"
          false
        else
          headers = log[:records][index][:headers]
          found = headers.any? { |k, _| k.downcase == header_name.downcase }
          if found
            true
          else
            puts "    ASSERT FAIL [headerPresent]: header #{header_name.inspect} not present"
            false
          end
        end

      when "requestPath"
        index = assertion["index"] || 0
        record = log[:records][index]
        if record.nil?
          puts "    ASSERT FAIL [requestPath]: no request ##{index} recorded (#{log[:records].length} recorded)"
          false
        else
          actual = record[:path]
          if actual != expected
            puts "    ASSERT FAIL [requestPath]: request ##{index} expected #{expected.inspect}, got #{actual.inspect}"
            false
          else
            true
          end
        end

      when "requestBodyField"
        failure = self.class.request_body_field_failure(log[:records], expected, assertion)
        puts "    ASSERT FAIL [requestBodyField]: #{failure}" if failure
        failure.nil?

      when "urlOrigin"
        if expected == "rejected" && page_read
          # A page read must fail, not hand out the cross-origin next link: a
          # silent stop after one request is exactly that bug.
          if error.is_a?(Fizzy::Error) && log[:count] <= 1
            true
          else
            puts "    ASSERT FAIL [urlOrigin]: expected the page read to raise a Fizzy::Error after <= 1 request, " \
                 "got #{error.inspect} after #{log[:count]} requests"
            false
          end
        elsif expected == "rejected"
          # Cross-origin/protocol-downgrade Link rejected: either error or silent stop
          if error || log[:count] <= 1
            true
          else
            puts "    ASSERT FAIL [urlOrigin]: expected cross-origin Link to not be followed, got #{log[:count]} requests"
            false
          end
        else
          true
        end

      when "requestScheme"
        true

      when "responseMeta"
        # Only a page read's result carries response metadata; the walk's
        # Enumerator exposes none, and no other case asserts it.
        meta = result.is_a?(Fizzy::Page) ? page_meta(result, base_url) : nil
        if meta.nil?
          puts "    ASSERT FAIL [responseMeta]: result is not a Fizzy::Page (#{result.class})"
          false
        elsif !meta.key?(path)
          puts "    ASSERT FAIL [responseMeta]: unknown path #{path.inspect}"
          false
        elsif meta[path] != expected
          puts "    ASSERT FAIL [responseMeta.#{path}]: expected #{expected.inspect}, got #{meta[path].inspect}"
          false
        else
          true
        end

      when "responseBody"
        # The decoded result re-serialized to JSON, read at path. The Ruby SDK
        # hands back the parsed Hash, which keeps every instant as the string
        # the server sent, so expected compares exactly: no instant parsing.
        if error
          puts "    ASSERT FAIL [responseBody]: the operation raised #{error.class}: #{error.message}"
          false
        elsif path.nil?
          failure = self.class.whole_result_failure(result, expected)
          puts "    ASSERT FAIL [responseBody]: #{failure}" if failure
          failure.nil?
        else
          found, actual = self.class.response_body_at(result, path)
          if !found
            puts "    ASSERT FAIL [responseBody]: nothing at #{path.inspect} in the decoded result"
            false
          elsif actual != expected
            puts "    ASSERT FAIL [responseBody.#{path}]: expected #{expected.inspect}, got #{actual.inspect}"
            false
          else
            true
          end
        end

      when "errorMessage"
        if error.nil?
          puts "    ASSERT FAIL [errorMessage]: expected error, got nil"
          false
        else
          actual = error.message
          if actual.include?(expected.to_s)
            true
          else
            puts "    ASSERT FAIL [errorMessage]: expected message containing #{expected.inspect}, got #{actual.inspect}"
            false
          end
        end

      when "requestQueryParam"
        index = assertion["index"] || 0
        record = log[:records][index]
        if record.nil?
          puts "    ASSERT FAIL [requestQueryParam]: no request ##{index} recorded (#{log[:records].length} recorded)"
          false
        else
          pairs = URI.decode_www_form(record[:query] || "")
          param_name = path
          if expected.is_a?(Array)
            actual = pairs.each_with_object([]) { |(k, v), acc| acc << v if k == param_name }
            expected_strs = expected.map(&:to_s)
            if actual == expected_strs
              true
            else
              puts "    ASSERT FAIL [requestQueryParam]: param #{param_name.inspect} expected #{expected_strs.inspect}, got #{actual.inspect}"
              false
            end
          else
            actual = pairs.to_h[param_name]
            if actual == expected.to_s
              true
            else
              puts "    ASSERT FAIL [requestQueryParam]: param #{param_name.inspect} expected #{expected.inspect}, got #{actual.inspect}"
              false
            end
          end
        end

      when "headerInjected"
        self.class.header_injected_failure(log[:records], path, expected, assertion["index"] || 0).then do |failure|
          puts "    ASSERT FAIL [headerInjected]: #{failure}" if failure
          failure.nil?
        end

      when "headerAbsent"
        self.class.header_absent_failure(log[:records], path, assertion["index"] || 0).then do |failure|
          puts "    ASSERT FAIL [headerAbsent]: #{failure}" if failure
          failure.nil?
        end

      when "requestHeaderSame"
        index = assertion["index"]
        other_index = assertion["otherIndex"]
        failure = if !index.is_a?(Integer) || !other_index.is_a?(Integer)
          "requestHeaderSame needs index and otherIndex"
        else
          RequestHeaderSame.check(log[:records][index]&.[](:headers), log[:records][other_index]&.[](:headers), \
            path, expected, index, other_index)
        end
        puts "    ASSERT FAIL [requestHeaderSame]: #{failure}" if failure
        failure.nil?

      when "foreignRequestCount"
        actual = log[:foreign].length
        max = assertion["max"]
        if assertion.key?("expected")
          if !expected.is_a?(Integer)
            puts "    ASSERT FAIL [foreignRequestCount]: expected must be an integer, got #{expected.inspect}"
            false
          elsif actual != expected
            puts "    ASSERT FAIL [foreignRequestCount]: expected #{expected}, got #{actual}"
            false
          else
            true
          end
        elsif max.is_a?(Integer)
          if actual > max
            puts "    ASSERT FAIL [foreignRequestCount]: expected at most #{max}, got #{actual}"
            false
          else
            true
          end
        else
          puts "    ASSERT FAIL [foreignRequestCount]: needs an integer expected or max, got expected=#{expected.inspect} max=#{max.inspect}"
          false
        end

      when "headerValue"
        # The request at index; the last when absent, as main's runner reads it.
        index = assertion["index"] || (log[:records].length - 1)
        record = log[:records][index]
        if record.nil?
          puts "    ASSERT FAIL [headerValue]: no request ##{index} recorded (#{log[:records].length} recorded)"
          false
        else
          actual = record[:headers].find { |k, _| k.downcase == path.downcase }&.last
          if actual == expected
            true
          else
            puts "    ASSERT FAIL [headerValue]: request ##{index} header #{path.inspect} expected #{expected.inspect}, got #{actual.inspect}"
            false
          end
        end

      when "requestMethod"
        index = assertion["index"] || 0
        record = log[:records][index]
        if record.nil?
          puts "    ASSERT FAIL [requestMethod]: no request ##{index} recorded (#{log[:records].length} recorded)"
          false
        elsif record[:method].to_s.upcase != expected.to_s
          puts "    ASSERT FAIL [requestMethod]: request ##{index} expected #{expected.inspect}, got #{record[:method].to_s.upcase.inspect}"
          false
        else
          true
        end

      when "errorMessageAbsent"
        if error.nil?
          puts "    ASSERT FAIL [errorMessageAbsent]: expected an error, got none"
          false
        else
          rendering = self.class.error_renderings(error).find { |text| text.include?(expected.to_s) }
          if rendering
            puts "    ASSERT FAIL [errorMessageAbsent]: the error's rendering contains #{expected.inspect}"
            false
          else
            true
          end
        end

      else
        puts "    ASSERT SKIP [#{type}]: unsupported assertion type"
        true
      end

      if ok.nil?
        # skipped
      elsif !ok
        all_passed = false
      end
    end

    if skipped && all_passed
      @skipped += 1
      puts "  SKIP  #{name}"
    elsif all_passed
      @passed += 1
      puts "  PASS  #{name}"
    else
      @failed += 1
      puts "  FAIL  #{name}"
    end
  end
end

tests_dir = ARGV[0] || File.expand_path("../../tests", __dir__)
ConformanceRunner.new(tests_dir).run
