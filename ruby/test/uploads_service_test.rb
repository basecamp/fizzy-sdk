# frozen_string_literal: true

require_relative "test_helper"
require "json"

# CreateDirectUpload's wire contract, from Rails' DirectUploadsController:
# the file's fields go under "blob" (params.expect(blob: [...])), and the
# response carries signed_id, attachable_sgid and the storage service's upload
# headers keyed by HTTP header name.
class UploadsServiceTest < Minitest::Test
  BASE = "https://fizzy.do"
  DIRECT_UPLOAD = "{\"id\":\"blob-1\",\"key\":\"k1\",\"filename\":\"a.png\",\"content_type\":\"image/png\",\"byte_size\":3,\"checksum\":\"rL0Y20zC+Fzt72VPzMSk2A==\",\"direct_upload\":{\"url\":\"https://storage.example.com/upload\",\"headers\":{\"Content-Type\":\"image/png\",\"Content-MD5\":\"rL0Y20zC+Fzt72VPzMSk2A==\",\"Content-Disposition\":\"inline; filename=\\\"a.png\\\"\",\"x-amz-meta-custom_key\":\"v1\"}},\"signed_id\":\"signed-123\",\"attachable_sgid\":\"sgid-456\"}"

  def setup
    @stubs = Faraday::Adapter::Test::Stubs.new
    @client = Fizzy::Client.new(config: Fizzy::Config.new(base_url: BASE), token_provider: Fizzy::StaticTokenProvider.new("t"))
    config = Fizzy::Config.new(base_url: BASE, max_retries: 0, base_delay: 0.0, max_jitter: 0.0)
    http = Fizzy::Http.new(config: config, token_provider: Fizzy::StaticTokenProvider.new("token"))
    stubs = @stubs
    http.instance_variable_set(:@faraday, Faraday.new(url: BASE) { |f|
      f.request :json
      f.response :raise_error
      f.adapter :test, stubs
    })
    @client.instance_variable_set(:@http, http)
  end

  def test_create_direct_sends_the_file_under_blob_and_keeps_every_upload_header
    sent = nil
    @stubs.post("/999/rails/active_storage/direct_uploads") do |env|
      sent = JSON.parse(env.body)
      [ 200, { "Content-Type" => "application/json" }, DIRECT_UPLOAD ]
    end

    blob = { filename: "a.png", content_type: "image/png", byte_size: 3, checksum: "rL0Y20zC+Fzt72VPzMSk2A==" }
    upload = @client.uploads.create_direct(account_id: "999", blob: blob)

    assert_equal({ "blob" => { "filename" => "a.png", "content_type" => "image/png", "byte_size" => 3,
                               "checksum" => "rL0Y20zC+Fzt72VPzMSk2A==" } }, sent)
    assert_equal "signed-123", upload["signed_id"]
    assert_equal "sgid-456", upload["attachable_sgid"]
    assert_equal JSON.parse(DIRECT_UPLOAD)["direct_upload"]["headers"], upload["direct_upload"]["headers"]
  end

  def test_the_typed_model_reads_signed_ids_and_every_header_verbatim
    upload = Fizzy::Types::DirectUpload.from_json(JSON.parse(DIRECT_UPLOAD))

    assert_equal "signed-123", upload.signed_id
    assert_equal "sgid-456", upload.attachable_sgid
    assert_equal JSON.parse(DIRECT_UPLOAD)["direct_upload"]["headers"], upload.direct_upload.headers
  end

  def test_create_direct_raises_on_a_validation_error
    @stubs.post("/999/rails/active_storage/direct_uploads") do
      [ 422, { "Content-Type" => "application/json" }, '{"error":"Validation failed"}' ]
    end

    assert_raises(Fizzy::ValidationError) do
      @client.uploads.create_direct(account_id: "999", blob: { filename: "a.png", content_type: "image/png", byte_size: 3, checksum: "x" })
    end
  end
end
