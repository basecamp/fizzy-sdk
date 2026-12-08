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
  # - +not_modified+: true when this is a revalidation (basecamp-sdk SPEC §13
  #   "Revalidated responses"): the executor's cache sent its validators, the
  #   origin answered this request 304, and this is the stored 200. False by
  #   default; set wrongly it hides a change, so never for a response the
  #   cache served without asking the origin. Read only on a GET answered
  #   2xx, where the request hooks report it as +from_cache+. {DefaultExecutor}
  #   keeps no store, so it never sets it.
  ExecutorResponse = Data.define(:status, :headers, :body, :url, :not_modified) do
    def initialize(status:, headers: {}, body: "", url: nil, not_modified: false)
      super(status: status, headers: headers, body: body, url: ExecutorResponse.url_or_nil(url),
        not_modified: not_modified ? true : false)
    end

    # A reported URL as a String, or nil when absent or blank.
    # @api private
    def self.url_or_nil(url)
      text = url&.to_s
      text.nil? || text.strip.empty? ? nil : text
    end

    # Whether a reply says it is a revalidation: any duck-typed reply, not
    # only an ExecutorResponse, and false for one with no +not_modified+.
    # @api private
    def self.not_modified?(reply)
      reply.respond_to?(:not_modified) && reply.not_modified ? true : false
    end
  end
end
