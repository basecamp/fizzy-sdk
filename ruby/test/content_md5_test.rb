# frozen_string_literal: true

require_relative "test_helper"
require "json"

# Fizzy::ContentMD5 against the shared vectors (conformance/vectors/content-md5.json),
# each case three ways: whole, one byte at a time, and 7/64/rest, so a
# block-boundary or carry bug in an incremental pass fails.
class ContentMD5Test < Minitest::Test
  # Read as UTF-8 whatever the locale: the vectors' comment carries a section sign.
  VECTORS = JSON.parse(File.read(File.expand_path("../../conformance/vectors/content-md5.json", __dir__),
    encoding: "UTF-8"))["cases"]

  def input(vector)
    vector.key?("utf8") ? vector["utf8"].b : (vector.dig("repeat", "byte") * vector.dig("repeat", "count")).b
  end

  def test_there_are_vectors
    assert_operator VECTORS.size, :>=, 20
  end

  VECTORS.each_with_index do |vector, i|
    define_method("test_vector_#{i}_whole") do
      assert_equal vector["contentMD5"], Fizzy::ContentMD5.of(input(vector)), vector["name"]
      digest, count = Fizzy::ContentMD5.of_io(StringIO.new(input(vector)))
      assert_equal vector["contentMD5"], digest, vector["name"]
      assert_equal input(vector).bytesize, count
    end

    define_method("test_vector_#{i}_byte_at_a_time") do
      bytes = input(vector)
      # The million-byte case one byte at a time is slow but it is the point.
      md5 = Fizzy::ContentMD5.new
      bytes.each_byte { |b| md5 << b.chr }
      assert_equal vector["contentMD5"], md5.base64digest, vector["name"]
      assert_equal bytes.bytesize, md5.bytesize
    end

    define_method("test_vector_#{i}_seven_sixty_four_rest") do
      bytes = input(vector)
      md5 = Fizzy::ContentMD5.new
      md5 << bytes.byteslice(0, 7).to_s << bytes.byteslice(7, 64).to_s << bytes.byteslice(71, bytes.bytesize).to_s
      assert_equal vector["contentMD5"], md5.base64digest, vector["name"]
    end
  end
end
