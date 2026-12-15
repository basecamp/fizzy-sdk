# frozen_string_literal: true

require_relative "test_helper"
require "pp"

# Every object the SDK keeps a credential in renders it as [REDACTED] in inspect and
# pretty_print, as Go's redaction.go renders its holders: the auth strategies and the
# static provider, the magic-link flow and the pending cookie it sends, the request an
# app executor is handed, and a client or flow holding any of them. The accessors that
# hand the credential back are unchanged.
class FizzyCredentialRenderingTest < Minitest::Test
  BEARER = "bearer-7f3a-secret"
  SESSION = "session-7f3a-secret"
  PENDING = "pending-7f3a-secret"
  CANARIES = [ BEARER, SESSION, PENDING, "7f3a" ].freeze

  def renderings(value)
    [ value.inspect, value.pretty_inspect, [ value ].inspect, { "k" => value }.pretty_inspect, "#{value}" ]
  end

  def assert_redacted(value, label)
    renderings(value).each do |text|
      CANARIES.each { |canary| refute_includes text, canary, "#{label} renders its credential: #{text}" }
    end
    assert_includes value.inspect, "[REDACTED]", label
    assert_includes value.pretty_inspect, "[REDACTED]", label
  end

  def flow_with_pending
    Fizzy::MagicLinkFlow.new(base_url: "https://fizzy.do", pending_token: PENDING)
  end

  def test_credential_holders_render_redacted
    holders = {
      "StaticTokenProvider" => Fizzy::StaticTokenProvider.new(BEARER),
      "BearerAuth" => Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new(BEARER)),
      "CookieAuth" => Fizzy::CookieAuth.new(SESSION),
      "MagicLinkFlow" => flow_with_pending,
      "PendingCookieAuth" => Fizzy::MagicLinkFlow::PendingCookieAuth.new(PENDING),
      "FlowCookieExecutor" => Fizzy::MagicLinkFlow::FlowCookieExecutor.new(->(_) { }, "pending_authentication_token=#{PENDING}"),
      "ExecutorRequest" => Fizzy::ExecutorRequest.new(method: "POST", url: "https://fizzy.do/session/magic_link.json",
        headers: { "Cookie" => "pending_authentication_token=#{PENDING}", "Authorization" => "Bearer #{BEARER}",
                   "Accept" => "application/json" }),
      "RequestOptions" => Fizzy::RequestOptions.new(headers: { "X-Csrf-Token" => "csrf-#{SESSION}" }),
      "ExecutorRequest with request options" => Fizzy::ExecutorRequest.new(method: "POST",
        url: "https://fizzy.do/999/boards.json", headers: { "X-Csrf-Token" => "csrf-#{SESSION}" },
        request_options: Fizzy::RequestOptions.new(headers: { "X-Csrf-Token" => "csrf-#{SESSION}" })),
      "bearer client" => Fizzy.client(access_token: BEARER, base_url: "https://fizzy.do"),
      "cookie client" => Fizzy.client(auth: Fizzy::CookieAuth.new(SESSION), base_url: "https://fizzy.do")
    }

    holders.each { |label, value| assert_redacted(value, label) }
  end

  def test_rendering_keeps_what_is_not_a_credential
    assert_includes Fizzy::CookieAuth.new(SESSION, cookie_name: "sid").inspect, 'cookie_name="sid"'
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "https://fizzy.do/my/identity.json",
      headers: { "Accept" => "application/json" })
    assert_includes request.inspect, "application/json"
    assert_includes request.inspect, "https://fizzy.do/my/identity.json"
    assert_includes Fizzy::MagicLinkFlow.new(base_url: "https://fizzy.do").inspect, "pending=nil"
  end

  def test_accessors_still_hand_the_credential_back
    assert_equal BEARER, Fizzy::StaticTokenProvider.new(BEARER).access_token
    assert_equal BEARER, Fizzy::BearerAuth.new(Fizzy::StaticTokenProvider.new(BEARER)).token_provider.access_token
    assert_equal PENDING, flow_with_pending.pending_token
    headers = {}
    Fizzy::CookieAuth.new(SESSION).authenticate(headers)
    assert_equal "session_token=#{SESSION}", headers["Cookie"]
    request = Fizzy::ExecutorRequest.new(method: "GET", url: "https://fizzy.do/x", headers: { "Cookie" => "c=#{PENDING}" })
    assert_equal "c=#{PENDING}", request.header("Cookie")
    assert_equal request, Fizzy::ExecutorRequest.new(method: "GET", url: "https://fizzy.do/x",
      headers: { "Cookie" => "c=#{PENDING}" })
  end

  # A provider the app wrote is the app's to render: BearerAuth names its class only.
  def test_bearer_auth_does_not_render_an_apps_provider
    provider = Class.new do
      include Fizzy::TokenProvider

      def initialize = @token = "app-7f3a-secret"
      def access_token = @token
    end.new

    auth = Fizzy::BearerAuth.new(provider)

    renderings(auth).each { |text| refute_includes text, "7f3a" }
    assert_includes auth.inspect, "Fizzy::BearerAuth"
  end
end
