# frozen_string_literal: true

module Fizzy
  # What an executor returns (basecamp-sdk SPEC §13 "Request Executor"): the
  # final response, whatever its status. A 4xx or 5xx is a response, not an
  # error: the SDK maps it, Retry-After and X-Request-Id included.
  #
  # - +status+: the final Integer HTTP status, 200 to 599 (anything else is a
  #   UsageError). A 3xx, 304 included, maps to an error: the SDK follows no
  #   redirect and sends no validator of its own.
  # - +headers+: a Hash (or nil) of header names to values; looked up
  #   case-insensitively. Anything else is a UsageError.
  # - +body+: the response body as a String (binary is fine).
  # - +url+: where the final response came from, when it is not the request's
  #   URL (the executor followed a redirect, or its stack moved the send), or
  #   nil. {DefaultExecutor} reports the URL it sent. A walk resolves its next
  #   link against it, and still follows only a link on the API origin. A
  #   blank url is no url.
  ExecutorResponse = Data.define(:status, :headers, :body, :url) do
    def initialize(status:, headers: {}, body: "", url: nil)
      super(status: status, headers: headers, body: body, url: ExecutorResponse.url_or_nil(url))
    end

    # A reported URL as a String, or nil when absent or blank.
    # @api private
    def self.url_or_nil(url)
      text = url&.to_s
      text.nil? || text.strip.empty? ? nil : text
    end
  end
end
