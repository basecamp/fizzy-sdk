# frozen_string_literal: true

require "uri"

module Fizzy
  # Hooks implementation that logs to Ruby's Logger.
  #
  # @example
  #   require "logger"
  #   logger = Logger.new($stdout)
  #   hooks = Fizzy::LoggerHooks.new(logger)
  #   client = Fizzy::Client.new(config: config, token_provider: provider, hooks: hooks)
  #
  # A URL is logged as {.loggable_url} renders it: its origin, and its path with
  # every segment that is not a literal of some route as +*+. Never its query
  # or fragment.
  class LoggerHooks
    include Hooks

    # +url+ as it may be logged: the origin, and the path with each segment
    # that (a trailing .json removed) is not a literal segment of some route
    # replaced by +*+, keeping the .json (+/999/devices/abc+ is
    # +/*/devices/*+, +/999/boards/x7.json+ is +/*/boards/*.json+). A value
    # segment can be a token (UnregisterDevice's push token is one), and a
    # query is the server's cursor, so neither is printed. No userinfo.
    # @param url [String, URI, nil]
    # @return [String]
    def self.loggable_url(url)
      uri = URI.parse(url.to_s)
      origin = Security.origin(uri.to_s)
      path = uri.path.to_s.split("/", -1).map { |segment| loggable_segment(segment) }.join("/")
      uri.scheme && uri.host ? "#{origin}#{path}" : "an unparsable URL"
    rescue URI::Error
      "an unparsable URL"
    end

    def self.loggable_segment(segment)
      if segment.empty? || Services::RouteLiterals::SEGMENTS.include?(segment.delete_suffix(".json"))
        segment
      else
        segment.end_with?(".json") ? "*.json" : "*"
      end
    end
    private_class_method :loggable_segment

    # @param logger [Logger] Ruby logger instance
    # @param level [Symbol] log level (:debug, :info, :warn, :error)
    def initialize(logger, level: :debug)
      @logger = logger
      @level = level
    end

    def on_request_start(info)
      @logger.send(@level, "HTTP #{info.method} #{LoggerHooks.loggable_url(info.url)} (attempt #{info.attempt})")
    end

    def on_request_end(info, result)
      if result.error
        @logger.send(@level, "HTTP #{info.method} #{LoggerHooks.loggable_url(info.url)} failed: #{result.error.message}")
      else
        cache_info = result.from_cache ? " (cached)" : ""
        @logger.send(@level, \
                     "HTTP #{info.method} #{LoggerHooks.loggable_url(info.url)} -> #{result.status_code}#{cache_info}" \
                     " (#{format("%.3f", result.duration)}s)")
      end
    end

    def on_retry(info, attempt, error, delay)
      @logger.send(@level, \
                   "Retrying #{info.method} #{LoggerHooks.loggable_url(info.url)} (attempt #{attempt})" \
                   " in #{format("%.2f", delay)}s: #{error.message}")
    end

    def on_paginate(url, page)
      @logger.send(@level, "Fetching page #{page}: #{LoggerHooks.loggable_url(url)}")
    end
  end
end
