# frozen_string_literal: true

module Fizzy
  # What {Services::UploadsExtensions#download} answers: a file Fizzy serves
  # behind an authenticated URL (README "Downloads").
  #
  # @!attribute [r] body
  #   @return [DownloadBody] the file's bytes, streamed; close it, read or not
  # @!attribute [r] content_type
  #   @return [String, nil] the answer's Content-Type, nil when it named none
  # @!attribute [r] content_length
  #   @return [Integer, nil] the answer's Content-Length, nil when unknown
  #   (none named, or the answer was content-encoded, so the length counts
  #   other bytes than the body reads)
  # @!attribute [r] filename
  #   @return [String] the URL's last path segment, percent-decoded, or
  #     "download" when it has none
  DownloadResult = Data.define(:body, :content_type, :content_length, :filename)
end
