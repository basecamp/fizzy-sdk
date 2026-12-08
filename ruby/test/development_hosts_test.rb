# frozen_string_literal: true

require_relative "test_helper"
require "webmock"
require "set"
require "tmpdir"

# Config#development_http_hosts: hosts that may use plain http, so an app, CLI or
# MCP server can reach a self-hosted or LAN Fizzy no localhost form covers. The
# exemption is from HTTPS only. Unlike localhost, a listed host gets no
# same-origin waiver: credentials still go only to the base URL's origin.
class FizzyDevelopmentHostsTest < Minitest::Test
  include WebMock::API

  DEV = "fizzy.10.0.1.1.nip.io"
  STORAGE = "storage.fizzy.10.0.1.1.nip.io"
  DEV_BASE = "http://#{DEV}:3006"
  TOKEN = "dev-secret"
  JSON_HEADERS = { "Content-Type" => "application/json" }.freeze

  # WebMock on for each test only: other files in this process need the real Net::HTTP.
  def setup
    WebMock.enable!
    WebMock.disable_net_connect!
  end

  def teardown
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def dev_config(base_url: DEV_BASE, hosts: [ DEV ], **opts)
    Fizzy::Config.new(base_url: base_url, development_http_hosts: hosts, max_retries: 1, **opts)
  end

  def dev_client(**opts)
    Fizzy::Client.new(config: dev_config(**opts), token_provider: Fizzy::StaticTokenProvider.new(TOKEN))
  end

  def refuses_origin(&block)
    error = assert_raises(Fizzy::UsageError, &block)
    assert_match(/not on the configured base URL's origin/, error.message)
    error
  end

  # -- Construction --

  def test_default_is_empty_and_frozen
    config = Fizzy::Config.new

    assert_equal [], config.development_http_hosts
    assert_predicate config.development_http_hosts, :frozen?
  end

  def test_listed_http_base_constructs_and_its_request_is_sent_with_the_credential
    stub = stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .with(headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(status: 200, body: "[]", headers: JSON_HEADERS)

    assert_equal [], dev_client.boards.list(account_id: "999").to_a
    assert_requested stub, times: 1
  end

  def test_fizzy_client_passes_the_hosts_through
    stub = stub_request(:get, "#{DEV_BASE}/999/boards.json").to_return(status: 200, body: "[]", headers: JSON_HEADERS)

    client = Fizzy.client(access_token: TOKEN, base_url: DEV_BASE, development_http_hosts: [ DEV ])

    assert_equal [], client.boards.list(account_id: "999").to_a
    assert_requested stub, times: 1
  end

  def test_unlisted_http_base_is_still_usage
    error = assert_raises(Fizzy::UsageError) { Fizzy::Config.new(base_url: DEV_BASE) }
    assert_match(/must use HTTPS/, error.message)
    assert_raises(Fizzy::UsageError) { Fizzy.client(access_token: TOKEN, base_url: DEV_BASE) }
  end

  def test_listing_one_host_does_not_admit_another
    assert_raises(Fizzy::UsageError) { dev_config(base_url: "http://evil.example.com") }
  end

  def test_a_subdomain_of_a_listed_host_is_not_matched
    error = assert_raises(Fizzy::UsageError) { dev_config(base_url: "http://#{STORAGE}:3006") }
    assert_match(/must use HTTPS/, error.message)
  end

  def test_a_parent_of_a_listed_host_is_not_matched
    assert_raises(Fizzy::UsageError) { dev_config(base_url: "http://nip.io") }
    assert_raises(Fizzy::UsageError) { dev_config(base_url: "http://10.0.1.1.nip.io") }
  end

  def test_match_is_case_insensitive_both_ways
    config = dev_config(base_url: "http://FIZZY.10.0.1.1.nip.io:3006", hosts: [ "Fizzy.10.0.1.1.NIP.io" ])

    assert_equal [ DEV ], config.development_http_hosts
    assert_equal "http://FIZZY.10.0.1.1.nip.io:3006", config.base_url
  end

  def test_any_port_is_accepted
    [ "http://#{DEV}", "http://#{DEV}:80", "http://#{DEV}:3006", "http://#{DEV}:8443" ].each do |base|
      assert_equal base, dev_config(base_url: base).base_url
    end
  end

  def test_ipv4_literal_is_accepted
    assert_equal "http://192.168.1.5:3006", dev_config(base_url: "http://192.168.1.5:3006", hosts: [ "192.168.1.5" ]).base_url
  end

  def test_userinfo_spelling_of_a_listed_host_is_not_matched
    # URI.parse, the parser Faraday dials with, reads the host as evil.test.
    assert_raises(Fizzy::UsageError) { dev_config(base_url: "http://listed.test@evil.test", hosts: [ "listed.test" ]) }
  end

  def test_malformed_entries_are_rejected
    [
      "http://#{DEV}", "#{DEV}:3006", "#{DEV}/", "#{DEV}/path", "*", "*.nip.io", "", " #{DEV}",
      "user@#{DEV}", "a..b", ".a.test", "a.test.", "::1", "[::1]", nil, 42
    ].each do |entry|
      error = assert_raises(Fizzy::UsageError, "entry #{entry.inspect}") { Fizzy::Config.new(development_http_hosts: [ entry ]) }
      assert_match(/bare host name/, error.message, "entry #{entry.inspect}")
    end
  end

  def test_a_bare_string_instead_of_a_list_is_rejected
    assert_raises(Fizzy::UsageError) { Fizzy::Config.new(development_http_hosts: DEV) }
  end

  def test_any_enumerable_of_strings_is_accepted
    assert_equal [ DEV ], Fizzy::Config.new(development_http_hosts: Set[DEV, DEV.upcase]).development_http_hosts
  end

  # Pins: the hosts are code only. from_env and from_file never pass any.
  def test_from_env_never_reads_the_hosts
    ENV["FIZZY_BASE_URL"] = DEV_BASE
    ENV["FIZZY_DEVELOPMENT_HTTP_HOSTS"] = DEV

    assert_raises(Fizzy::UsageError) { Fizzy::Config.from_env }
  ensure
    ENV.delete("FIZZY_BASE_URL")
    ENV.delete("FIZZY_DEVELOPMENT_HTTP_HOSTS")
  end

  def test_from_file_never_reads_the_hosts
    Dir.mktmpdir do |dir|
      path = File.join(dir, "config.json")
      File.write(path, JSON.generate("base_url" => DEV_BASE, "development_http_hosts" => [ DEV ]))

      assert_raises(Fizzy::UsageError) { Fizzy::Config.from_file(path) }
    end
  end

  def test_load_from_env_checks_against_the_configs_own_hosts
    config = dev_config(base_url: "https://fizzy.do")
    ENV["FIZZY_BASE_URL"] = DEV_BASE
    config.load_from_env

    assert_equal DEV_BASE, config.base_url

    ENV["FIZZY_BASE_URL"] = "http://#{STORAGE}:3006"
    assert_raises(Fizzy::UsageError) { config.load_from_env }
  ensure
    ENV.delete("FIZZY_BASE_URL")
  end

  # -- Same origin still holds --

  def test_an_absolute_url_on_the_listed_base_origin_is_accepted
    stub = stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .with(headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(status: 200, body: "[]", headers: JSON_HEADERS)
    client = dev_client

    client.get("#{DEV_BASE}/999/boards.json")
    client.http.get_absolute("#{DEV_BASE}/999/boards.json")
    assert_requested stub, times: 2
  end

  def test_an_absolute_url_on_another_listed_host_is_refused_and_gets_no_credential
    foreign = stub_request(:any, /#{Regexp.escape(STORAGE)}/)
    client = dev_client(hosts: [ DEV, STORAGE ])

    refuses_origin { client.get("http://#{STORAGE}:3006/999/boards.json") }
    refuses_origin { client.http.get_absolute("http://#{STORAGE}:3006/999/boards.json") }
    refuses_origin { client.get("http://#{DEV}:3007/999/boards.json") }
    assert_not_requested foreign
    assert_not_requested :any, /:3007/
  end

  def test_a_two_page_walk_on_a_listed_base_follows_its_own_origin
    stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .to_return(status: 200, body: '[{"id":"1"}]',
        headers: JSON_HEADERS.merge("Link" => "<#{DEV_BASE}/999/boards.json?page=2>; rel=\"next\""))
    page2 = stub_request(:get, "#{DEV_BASE}/999/boards.json?page=2")
      .with(headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(status: 200, body: '[{"id":"2"}]', headers: JSON_HEADERS)

    assert_equal %w[1 2], dev_client.boards.list(account_id: "999").map { |b| b["id"] }
    assert_requested page2, times: 1
  end

  def test_a_link_to_another_listed_host_is_refused_and_never_sent
    stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .to_return(status: 200, body: '[{"id":"1"}]',
        headers: JSON_HEADERS.merge("Link" => "<http://#{STORAGE}:3006/999/boards.json?page=2>; rel=\"next\""))
    foreign = stub_request(:any, /#{Regexp.escape(STORAGE)}/)

    error = assert_raises(Fizzy::APIError) { dev_client(hosts: [ DEV, STORAGE ]).boards.list(account_id: "999").to_a }
    assert_match(/Cross-origin pagination link rejected/, error.message)
    assert_not_requested foreign
  end

  def test_a_continuation_on_another_listed_host_is_refused
    foreign = stub_request(:any, /#{Regexp.escape(STORAGE)}/)
    client = dev_client(hosts: [ DEV, STORAGE ])

    error = assert_raises(Fizzy::UsageError) do
      client.boards.list_page(account_id: "999", continuation: "http://#{STORAGE}:3006/999/boards.json?page=2")
    end
    assert_match(/Page continuation is not on the configured base URL's origin/, error.message)
    assert_not_requested foreign
  end

  def test_an_https_base_never_goes_down_to_a_listed_http_host
    down = stub_request(:any, /\Ahttp:/)
    client = dev_client(base_url: "https://#{DEV}")

    refuses_origin { client.get("http://#{DEV}/999/boards.json") }
    refuses_origin { client.http.get_absolute("http://#{DEV}/999/boards.json") }
    assert_not_requested down
  end

  def test_an_https_base_refuses_a_link_down_to_a_listed_http_host
    stub_request(:get, "https://#{DEV}/999/boards.json")
      .to_return(status: 200, body: '[{"id":"1"}]',
        headers: JSON_HEADERS.merge("Link" => "<http://#{DEV}/999/boards.json?page=2>; rel=\"next\""))
    down = stub_request(:any, /\Ahttp:/)

    error = assert_raises(Fizzy::APIError) { dev_client(base_url: "https://#{DEV}").boards.list(account_id: "999").to_a }
    assert_match(/Cross-origin pagination link rejected/, error.message)
    assert_not_requested down
  end

  def test_an_https_base_does_not_follow_a_redirect_down_to_a_listed_http_host
    stub_request(:get, "https://#{DEV}/999/boards.json")
      .to_return(status: 302, headers: { "Location" => "http://#{DEV}/999/boards.json" })
    down = stub_request(:any, /\Ahttp:/)

    error = assert_raises(Fizzy::UsageError) { dev_client(base_url: "https://#{DEV}").boards.list(account_id: "999").to_a }
    assert_match(/Redirect off the Fizzy origin/, error.message)
    assert_not_requested down
  end

  def test_a_redirect_to_another_listed_host_is_refused
    stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .to_return(status: 302, headers: { "Location" => "http://#{STORAGE}:3006/999/boards.json" })
    foreign = stub_request(:any, /#{Regexp.escape(STORAGE)}/)

    error = assert_raises(Fizzy::UsageError) { dev_client(hosts: [ DEV, STORAGE ]).boards.list(account_id: "999").to_a }
    assert_match(/Redirect off the Fizzy origin/, error.message)
    assert_not_requested foreign
  end

  # -- Executors --

  # Under an app executor the origin gates run before the app is handed anything,
  # so this pins the listed host's same-origin requirement there.
  def test_an_app_executor_is_never_handed_another_listed_host
    calls = []
    executor = lambda do |request|
      calls << request.url
      Fizzy::ExecutorResponse.new(status: 200, headers: {}, body: "[]")
    end
    client = Fizzy::Client.new(config: dev_config(hosts: [ DEV, STORAGE ]), executor: executor)

    assert_raises(Fizzy::UsageError) { client.get("http://#{STORAGE}:3006/999/boards.json") }
    assert_raises(Fizzy::UsageError) { client.get("http://#{DEV}:3007/999/boards.json") }
    assert_empty calls

    client.boards.list(account_id: "999").to_a
    assert_equal [ "#{DEV_BASE}/999/boards.json" ], calls
  end

  def test_the_default_executor_sends_to_the_listed_base_and_refuses_another_listed_host
    stub = stub_request(:get, "#{DEV_BASE}/999/boards.json")
      .with(headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(status: 200, body: "[]", headers: JSON_HEADERS)
    foreign = stub_request(:any, /#{Regexp.escape(STORAGE)}/)
    default = Fizzy::DefaultExecutor.new(config: dev_config(hosts: [ DEV, STORAGE ]),
      token_provider: Fizzy::StaticTokenProvider.new(TOKEN))

    response = default.call(Fizzy::ExecutorRequest.new(method: "GET", url: "#{DEV_BASE}/999/boards.json", headers: {}))
    assert_equal 200, response.status
    assert_requested stub, times: 1

    refuses_origin do
      default.call(Fizzy::ExecutorRequest.new(method: "GET", url: "http://#{STORAGE}:3006/999/boards.json", headers: {}))
    end
    assert_not_requested foreign
  end

  # -- Magic-link sign-in --

  def test_magic_link_flow_signs_in_to_a_listed_http_host
    created = stub_request(:post, "#{DEV_BASE}/session.json")
      .to_return(status: 201, body: '{"pending_authentication_token":"pend-1"}', headers: JSON_HEADERS)
    redeemed = stub_request(:post, "#{DEV_BASE}/session/magic_link.json")
      .with(headers: { "Cookie" => "pending_authentication_token=pend-1" })
      .to_return(status: 200, body: '{"session_token":"sess-1","requires_signup_completion":false}', headers: JSON_HEADERS)

    flow = Fizzy::MagicLinkFlow.new(base_url: DEV_BASE, development_http_hosts: [ DEV ])
    flow.create_session(email_address: "jane@example.com")

    assert_equal "sess-1", flow.redeem(code: "ABC123")["session_token"]
    assert_requested created, times: 1
    assert_requested redeemed, times: 1
  end

  def test_magic_link_flow_refuses_an_http_host_it_was_not_given
    error = assert_raises(Fizzy::UsageError) { Fizzy::MagicLinkFlow.new(base_url: DEV_BASE) }
    assert_match(/must use HTTPS/, error.message)
    assert_raises(Fizzy::UsageError) do
      Fizzy::MagicLinkFlow.new(base_url: "http://#{STORAGE}:3006", development_http_hosts: [ DEV ])
    end
  end

  def test_magic_link_flow_under_an_app_executor_is_held_to_the_listed_base_origin
    calls = []
    executor = lambda do |request|
      calls << request.url
      Fizzy::ExecutorResponse.new(status: 201, headers: JSON_HEADERS, body: '{"pending_authentication_token":"pend-1"}')
    end

    Fizzy::MagicLinkFlow.new(base_url: DEV_BASE, development_http_hosts: [ DEV ], executor: executor)
      .create_session(email_address: "jane@example.com")
    assert_equal [ "#{DEV_BASE}/session.json" ], calls
  end

  # -- Predicate --

  def test_permits_cleartext_predicate
    hosts = [ DEV ]

    assert Fizzy::Security.permits_cleartext?("http://#{DEV}:3006/x", hosts)
    assert Fizzy::Security.permits_cleartext?("HTTP://#{DEV.upcase}/x", hosts)
    assert Fizzy::Security.permits_cleartext?("http://localhost:3000/x", hosts)
    assert Fizzy::Security.permits_cleartext?("http://localhost:3000/x")
    refute Fizzy::Security.permits_cleartext?("http://#{DEV}/x")
    refute Fizzy::Security.permits_cleartext?("http://#{STORAGE}/x", hosts)
    refute Fizzy::Security.permits_cleartext?("http://#{DEV}@evil.test/x", hosts)
    refute Fizzy::Security.permits_cleartext?("ws://#{DEV}/x", hosts)
    refute Fizzy::Security.permits_cleartext?("http://[bad", hosts)
  end

  def test_the_config_less_helper_keeps_the_plain_localhost_rule
    assert_raises(Fizzy::UsageError) { Fizzy::Security.require_https_unless_localhost!("http://#{DEV}/x") }
  end
end
