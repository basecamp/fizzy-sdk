# frozen_string_literal: true

require_relative "test_helper"

# Path arguments, the account id among them, are each escaped as exactly one
# path segment, and a value that cannot be one (empty, ".", "..") is refused as
# a usage error before anything is sent.
class FizzyPathParamsTest < Minitest::Test
  BASE = "https://fizzy.do"

  # An app executor that records each request's URL and answers with +body+.
  class Recorder
    attr_reader :urls

    def initialize(body)
      @body = body
      @urls = []
    end

    def call(request)
      @urls << request.url
      Fizzy::ExecutorResponse.new(status: 200, headers: { "Content-Type" => "application/json" }, body: @body)
    end
  end

  def client(executor)
    Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE), executor: executor)
  end

  def test_each_argument_is_escaped_as_one_segment
    recorder = Recorder.new("{}")
    client(recorder).boards.get(account_id: "9/9 x", board_id: "1/closure?x#y%z w")

    assert_equal [ "#{BASE}/9%2F9%20x/boards/1%2Fclosure%3Fx%23y%25z%20w" ], recorder.urls
  end

  def test_a_page_read_escapes_its_arguments
    recorder = Recorder.new("[]")
    client(recorder).cards.list_column_cards_page(account_id: "999", board_id: "b/1", column_id: "c 1?")

    assert_equal [ "#{BASE}/999/boards/b%2F1/columns/c%201%3F/cards.json" ], recorder.urls
  end

  def test_everything_but_unreserved_characters_is_escaped
    recorder = Recorder.new("{}")
    client(recorder).boards.get(account_id: "999", board_id: "a!b'c(d)e*f-g.h_i~j\u00e9")

    assert_equal [ "#{BASE}/999/boards/a%21b%27c%28d%29e%2Af-g.h_i~j%C3%A9" ], recorder.urls
  end

  def test_a_value_is_escaped_as_utf8_whatever_its_encoding
    recorder = Recorder.new("{}")
    client(recorder).boards.get(account_id: "999", board_id: "\u00e9".encode(Encoding::ISO_8859_1))

    assert_equal [ "#{BASE}/999/boards/%C3%A9" ], recorder.urls
  end

  def test_refuses_a_dot_segment_in_another_encoding_and_invalid_bytes
    recorder = Recorder.new("{}")
    assert_raises(Fizzy::UsageError) { client(recorder).boards.get(account_id: "999", board_id: ".".encode(Encoding::UTF_16LE)) }
    assert_raises(Fizzy::UsageError) { client(recorder).boards.get(account_id: "999", board_id: (+"a\xFFb").force_encoding(Encoding::UTF_8)) }
    assert_empty recorder.urls
  end

  [ "", ".", "..", nil ].each do |value|
    define_method("test_refuses_#{value.inspect}_before_sending_anything") do
      recorder = Recorder.new("{}")
      assert_raises(Fizzy::UsageError) { client(recorder).boards.get(account_id: "999", board_id: value) }
      assert_raises(Fizzy::UsageError) { client(recorder).boards.get(account_id: value, board_id: "1") }
      assert_raises(Fizzy::UsageError) do
        client(recorder).cards.list_column_cards_page(account_id: "999", board_id: "b1", column_id: value)
      end
      assert_empty recorder.urls
    end
  end
end
