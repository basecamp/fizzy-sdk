# frozen_string_literal: true

require_relative "test_helper"
require "webmock"

# A Retry-After past Http::MAX_RETRY_AFTER_SECONDS is not sat out: the answer is
# raised at once, unresent, carrying the server's value. One at or under it is
# honoured.
class FizzyRetryAfterCeilingTest < Minitest::Test
  include WebMock::API

  BASE = "https://fizzy.do"
  BOARDS = "#{BASE}/1/boards.json".freeze
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze
  LIMIT = Fizzy::Http::RETRY_AFTER_LIMIT_SECONDS
  FAR_FUTURE = "Fri, 31 Dec 9999 23:59:59 GMT"

  PAST_CEILING = {
    "86400" => 86_400,
    "99999999999" => LIMIT,
    "1234567890123456789012345" => LIMIT,
    FAR_FUTURE => LIMIT
  }.freeze

  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
    @config = Fizzy::Config.new(base_url: BASE, max_retries: 3, base_delay: 0.0, max_jitter: 0.0)
  end

  def teardown
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def test_parse_retry_after
    http = Fizzy::Http.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    {
      nil => nil, "" => nil, "0" => nil, "1" => 1, "60" => 60, "86400" => 86_400,
      "2147483646" => 2_147_483_646, "2147483647" => LIMIT, "2147483648" => LIMIT,
      "0000000000002147483647" => LIMIT, "0000000000000000000000060" => 60,
      "99999999999" => LIMIT, "1234567890123456789012345" => LIMIT, FAR_FUTURE => LIMIT,
      "Thu, 01 Jan 1970 00:00:00 GMT" => nil,
      "+5" => nil, "-5" => nil, "1_0" => nil, "0x10" => nil, "1.5" => nil, " 5" => nil, "soon" => nil
    }.each do |header, want|
      got = http.send(:parse_retry_after, header)
      if want.nil?
        assert_nil got, "parse_retry_after(#{header.inspect})"
      else
        assert_equal want, got, "parse_retry_after(#{header.inspect})"
      end
    end
  end

  def test_an_http_date_is_rounded_up
    http = Fizzy::Http.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    # Between 60 and 61 seconds away: rounded up it reads 61, past the ceiling;
    # truncated it would read 60, be waited out, and resend before the date.
    date = Time.at(Time.now.to_i + Fizzy::Http::MAX_RETRY_AFTER_SECONDS + 1).httpdate

    assert_equal Fizzy::Http::MAX_RETRY_AFTER_SECONDS + 1, http.send(:parse_retry_after, date)
  end

  def test_a_get_does_not_wait_out_a_retry_after_past_the_ceiling
    PAST_CEILING.each do |header, want|
      WebMock.reset!
      stub_request(:get, BOARDS)
        .to_return({ status: 429, headers: { "Retry-After" => header } },
          { status: 200, headers: JSON_HEADERS, body: "[]" })
      client = Fizzy::Client.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
      slept = record_sleeps(client.http)

      error, elapsed = timed { assert_raises(Fizzy::RateLimitError) { client.boards.list(account_id: "1").to_a } }

      assert_equal want, error.retry_after, header
      assert_match(/Try again in #{want} seconds/, error.hint)
      assert_empty slept, header
      assert_requested :get, BOARDS, times: 1
      assert_operator elapsed, :<, 5, header
    end
  end

  def test_the_default_executor_does_not_wait_out_a_retry_after_past_the_ceiling
    PAST_CEILING.each do |header, want|
      WebMock.reset!
      stub_request(:get, BOARDS)
        .to_return({ status: 429, headers: { "Retry-After" => header } },
          { status: 200, headers: JSON_HEADERS, body: "[]" })
      executor = Fizzy::DefaultExecutor.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
      slept = record_sleeps(executor.instance_variable_get(:@http))
      client = Fizzy::Client.new(config: @config, executor: executor)

      error, elapsed = timed { assert_raises(Fizzy::RateLimitError) { client.boards.list(account_id: "1").to_a } }

      assert_equal want, error.retry_after, header
      assert_empty slept, header
      assert_requested :get, BOARDS, times: 1
      assert_operator elapsed, :<, 5, header
    end
  end

  def test_a_retry_after_at_the_ceiling_is_honoured
    stub_request(:get, BOARDS)
      .to_return({ status: 429, headers: { "Retry-After" => "60" } },
        { status: 200, headers: JSON_HEADERS, body: "[]" })
    client = Fizzy::Client.new(config: @config, token_provider: Fizzy::StaticTokenProvider.new("t"))
    slept = record_sleeps(client.http)

    assert_equal [], client.boards.list(account_id: "1").to_a
    assert_equal [ 60 ], slept
    assert_requested :get, BOARDS, times: 2
  end

  private

  # Records the client's sleeps instead of sleeping them.
  def record_sleeps(http)
    slept = []
    http.define_singleton_method(:sleep) { |seconds| slept << seconds }
    slept
  end

  def timed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [ result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - start ]
  end
end
