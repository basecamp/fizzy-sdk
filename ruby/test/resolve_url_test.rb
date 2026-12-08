# frozen_string_literal: true

# spec/url-resolution.md: every shared conformance vector, then the Ruby
# surface the vectors cannot see.

require "test_helper"
require "json"

class ResolveUrlTest < Minitest::Test
  VECTORS_PATH = File.expand_path("../../conformance/vectors/url-resolution.json", __dir__)
  # Read as UTF-8 whatever the locale.
  VECTORS = JSON.parse(File.read(VECTORS_PATH, encoding: "UTF-8"))
  DEFAULTS = VECTORS.fetch("defaults")

  # A client and the account its URLs resolve in.
  Resolver = Struct.new(:client, :account_id) do
    def resolve_url(url, origins: nil)
      client.resolve_url(url, account_id: account_id, origins: origins)
    end
  end

  def account(base_url: DEFAULTS["base_url"], account_id: DEFAULTS["account_id"])
    Resolver.new(Fizzy.client(access_token: "test", base_url: base_url), account_id)
  end

  # camelCase vector names to the Ruby spelling, derived here rather than read
  # back from the emitted table.
  def snake(name)
    name.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.to_sym
  end

  def test_the_vectors_are_all_here
    refute_empty VECTORS["cases"]
    assert_equal 218, VECTORS["cases"].size
    assert VECTORS["cases"].any? { |c| c["expect"]["outcome"] == "origins_error" }
    assert VECTORS["cases"].any? { |c| c["expect"]["anchor"] }
  end

  def test_every_conformance_vector
    cases = VECTORS["cases"]
    refute_empty cases, "the vector file has no cases"

    failures = cases.filter_map do |c|
      problem = check_case(c)
      "#{c["name"]} (#{c["url"]}): #{problem}" if problem
    end

    assert_empty failures, "#{failures.size} of #{cases.size} vectors failed:\n#{failures.join("\n")}"
  end

  def check_case(c)
    expect = c["expect"]
    resolver = account(base_url: c.fetch("base_url", DEFAULTS["base_url"]), account_id: c.fetch("account_id", DEFAULTS["account_id"]))
    if expect["outcome"] == "origins_error"
      begin
        got = resolver.resolve_url(c["url"], origins: c["origins"])
        "want a usage error, got #{got.inspect}"
      rescue Fizzy::UsageError
        nil
      end
    else
      got = resolver.resolve_url(c["url"], origins: c["origins"])
      [
        [ got.outcome, expect["outcome"].to_sym, "outcome" ],
        [ got.account_id, expect["account_id"], "account_id" ],
        *resource_checks(got.resource, expect)
      ].filter_map { |actual, wanted, what| "#{what} = #{actual.inspect}, want #{wanted.inspect}" unless actual == wanted }.first
    end
  end

  # Absences are compared too: an absent anchor must be nil. Types are
  # compared, and the params' order, since a Hash compares unordered.
  def resource_checks(ref, expect)
    if expect["outcome"] != "resource"
      [ [ ref, nil, "resource" ] ]
    elsif ref.nil?
      [ [ nil, :a_resource, "resource" ] ]
    else
      typed = ->(pairs) { pairs.map { |k, v| [ k, v, v.class ] } }
      [
        [ ref.kind, snake(expect["kind"]), "kind" ],
        [ ref.operation, expect["operation"], "operation" ],
        [ typed.(ref.params.to_a), typed.(expect["params"].map { |name, value| [ snake(name), value ] }), "params" ],
        [ [ ref.anchor, ref.anchor.class ], [ expect["anchor"], expect["anchor"].class ], "anchor" ]
      ]
    end
  end

  # params splat into the generated read beside account_id: the operation's
  # method takes exactly these keywords (besides account_id and request_options).
  def test_params_are_the_generated_read_methods_keywords
    services = Dir[File.expand_path("../lib/fizzy/generated/services/*_service.rb", __dir__)].map { |f| File.read(f, encoding: "UTF-8") }

    Fizzy::ResourceRoutes::ROUTES.each do |route|
      source = services.find { |s| s.include?("operation: #{route[:operation].inspect}") }
      assert source, "#{route[:operation]}: no generated service calls it"
      method = source[/def \w+\(([^)]*)\)\n\s+with_operation\([^\n]*operation: #{Regexp.escape(route[:operation].inspect)}/, 1]
      assert method, "#{route[:operation]}: no generated method found"
      keywords = method.scan(/(\w+):(?!\s*nil)/).flatten.map(&:to_sym) - [ :account_id ]

      assert_equal route[:labels].map { |label| label[:key] }, keywords, route[:operation]
    end
  end

  def test_the_kinds_are_the_routes_kinds
    assert_equal 9, Fizzy::ResourceRoutes::KINDS.size
    assert_equal Fizzy::ResourceRoutes::ROUTES.map { |route| route[:kind] }, Fizzy::ResourceRoutes::KINDS
  end

  def test_the_result_is_frozen_all_the_way_down
    got = account.resolve_url("https://app.fizzy.do/1234567/cards/42/comments/03f5v9zo9qlcwwpyc0ascnikz#comment_03f5v9zo9qlcwwpyc0ascnikz")

    assert_predicate got, :resource?
    [ got, got.account_id, got.resource, got.resource.params, got.resource.anchor, got.resource[:comment_id] ].each do |part|
      assert_predicate part, :frozen?
    end
    assert_equal({ card_number: 42, comment_id: "03f5v9zo9qlcwwpyc0ascnikz" }, got.resource.params)
    assert_raises(FrozenError) { got.resource.params[:card_number] = 5 }
  end

  def test_predicates
    {
      "https://app.fizzy.do/1234567/cards/2" => :resource?,
      "https://app.fizzy.do/7654321/cards/2" => :other_account?,
      "https://app.fizzy.do/1234567/cards" => :unrecognized?,
      "https://example.com/1234567/cards/2" => :foreign?,
      "nope" => :invalid?
    }.each do |url, predicate|
      got = account.resolve_url(url)
      assert got.public_send(predicate), "#{url}: #{got.inspect}"
      assert_equal 1, Fizzy::ResolvedUrl.outcomes.count { |o| got.public_send(:"#{o}?") }
    end
  end

  # Ruby's split drops trailing empty fields unless told not to.
  def test_trailing_and_inner_empty_segments
    assert_predicate account.resolve_url("https://app.fizzy.do/1234567/cards/2/"), :resource?
    assert_predicate account.resolve_url("https://app.fizzy.do/1234567/cards/2//"), :invalid?
    assert_predicate account.resolve_url("https://app.fizzy.do//"), :invalid?
    assert_predicate account.resolve_url("https://app.fizzy.do/1234567//2"), :invalid?
  end

  # Integer() and to_i accept spellings an integer label must not.
  def test_integer_spellings
    card = ->(n) { account.resolve_url("https://app.fizzy.do/1234567/cards/#{n}") }

    assert_equal 2_147_483_647, card.("2147483647").resource[:card_number]
    assert_equal 2_147_483_648, card.("2147483648").resource[:card_number]
    assert_equal 9_223_372_036_854_775_807, card.("9223372036854775807").resource[:card_number]
    %w[9223372036854775808 99999999999999999999 1_000 12abc 0x1F 012 0 +1 -1].each do |n|
      assert_predicate card.(n), :unrecognized?, n
    end
  end

  def test_what_is_not_a_url_string_is_invalid
    assert_predicate account.resolve_url(nil), :invalid?
    assert_predicate account.resolve_url(42), :invalid?
    assert_predicate account.resolve_url("https://app.fizzy.do/1234567/\xFF".dup.force_encoding("UTF-8")), :invalid?
    assert_predicate account.resolve_url("https://app.fizzy.do/1234567/café"), :invalid?
    assert_predicate account.resolve_url(URI("https://app.fizzy.do/1234567/cards/2")), :resource?
  end

  # A 30-digit slug compares as digits; parsing it would overflow or round in
  # other languages, and leading zeros are not part of the id.
  def test_account_ids_compare_as_digit_strings
    long = "123456789012345678901234567890"
    got = account(account_id: "000#{long}").resolve_url("https://app.fizzy.do/0#{long}/cards/1")

    assert_equal [ :resource, long ], [ got.outcome, got.account_id ]
    other = account.resolve_url("https://app.fizzy.do/#{long}/cards/1")
    assert_equal [ :other_account, long ], [ other.outcome, other.account_id ]
  end

  # A bad origin is refused before the URL is so much as looked at.
  def test_a_malformed_configured_account_id_is_another_account
    got = account(account_id: "\xFF".b.force_encoding("UTF-8")).resolve_url("https://app.fizzy.do/1234567/cards/1")
    assert_predicate got, :other_account?
  end

  def test_origins_are_validated_before_the_url_is_read
    untouchable = Class.new(String) do
      def b = raise("the url was read")
      def is_a?(*) = raise("the url was read")
    end.new("https://app.fizzy.do/1234567/cards/2")

    assert_raises(Fizzy::UsageError) { account.resolve_url(untouchable, origins: [ "ftp://example.com" ]) }
  end

  def test_origins_are_validated
    assert_predicate account.resolve_url("https://staging.example/1234567/cards/2", origins: "https://STAGING.example:443"), :resource?
    [ 42, :nope, "https://a.example/x", "https://a.example?x", "https://u@a.example", "https://a.example:0", "https:// a.example", "https://[::1]", "http://[::1]:3000" ].each do |origin|
      assert_raises(Fizzy::UsageError, origin.inspect) { account.resolve_url("https://app.fizzy.do/", origins: [ origin ]) }
    end
    assert_raises(Fizzy::UsageError) { account.resolve_url("x", origins: :nope) }
  end

  def test_a_self_hosted_base_url_gets_no_production_family
    hosted = account(base_url: "https://fizzy.example.com")

    assert_predicate hosted.resolve_url("https://fizzy.example.com/1234567/cards/2"), :resource?
    assert_predicate hosted.resolve_url("https://app.fizzy.do/1234567/cards/2"), :foreign?
  end
end
