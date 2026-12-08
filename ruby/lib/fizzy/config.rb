# frozen_string_literal: true

require "json"

module Fizzy
  # Configuration for the Fizzy API client.
  #
  # @example Creating config with defaults
  #   config = Fizzy::Config.new
  #
  # @example Creating config with custom values
  #   config = Fizzy::Config.new(
  #     base_url: "https://app.fizzy.do",
  #     timeout: 60,
  #     max_retries: 3
  #   )
  #
  # @example Loading config from environment
  #   config = Fizzy::Config.from_env
  class Config
    # @return [String] API base URL
    attr_accessor :base_url

    # @return [Integer] request timeout in seconds
    attr_accessor :timeout

    # @return [Integer] maximum retry attempts for GET requests
    attr_accessor :max_retries

    # @return [Float] initial backoff delay in seconds
    attr_accessor :base_delay

    # @return [Float] maximum jitter to add to delays in seconds
    attr_accessor :max_jitter

    # @return [Integer] maximum pages to fetch in paginated requests
    attr_accessor :max_pages

    # Hosts that may use plain http, as localhost may (see #initialize).
    # Validated, lowercased and frozen at construction. Settable in code only:
    # never read from the environment or a config file.
    # @return [Array<String>]
    attr_reader :development_http_hosts

    # One bare host name or IPv4 literal: dot-separated labels of letters,
    # digits, "_" and "-". No scheme, port, path, userinfo, wildcard or empty
    # label.
    DEVELOPMENT_HOST = /\A[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?(?:\.[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?)*\z/i
    private_constant :DEVELOPMENT_HOST

    # Default values
    DEFAULT_BASE_URL = "https://app.fizzy.do"
    DEFAULT_TIMEOUT = 30
    DEFAULT_MAX_RETRIES = 3
    DEFAULT_BASE_DELAY = 1.0
    DEFAULT_MAX_JITTER = 0.1
    DEFAULT_MAX_PAGES = 10_000

    # Creates a new configuration with the given options.
    #
    # @param base_url [String] API base URL
    # @param timeout [Integer] request timeout in seconds
    # @param max_retries [Integer] total attempts per retryable request, floored at one
    # @param base_delay [Float] initial backoff delay
    # @param max_jitter [Float] maximum jitter
    # @param max_pages [Integer] maximum pages to fetch
    # @param development_http_hosts [Enumerable<String>, nil] hosts that may
    #   use plain http, for a self-hosted or LAN Fizzy no localhost form
    #   covers (say +fizzy.10.0.1.1.nip.io+, reached from an app, CLI or MCP
    #   server on another machine). Set it only in development. Each entry is
    #   a bare host (no scheme, port, path, userinfo or wildcard), matched
    #   exactly and case-insensitively, on any port. It exempts those hosts
    #   from HTTPS only, never from the same-origin checks: credentials still
    #   go only to the base URL's origin. The platform analogues are Apple ATS
    #   NSExceptionDomains and Android network_security_config
    #   cleartextTrafficPermitted.
    # @raise [UsageError] when an entry is not a bare host
    def initialize(
      base_url: DEFAULT_BASE_URL,
      timeout: DEFAULT_TIMEOUT,
      max_retries: DEFAULT_MAX_RETRIES,
      base_delay: DEFAULT_BASE_DELAY,
      max_jitter: DEFAULT_MAX_JITTER,
      max_pages: DEFAULT_MAX_PAGES,
      development_http_hosts: nil
    )
      @development_http_hosts = normalize_development_http_hosts(development_http_hosts)
      @base_url = normalize_url(base_url)
      @timeout = timeout
      @max_retries = max_retries
      @base_delay = base_delay
      @max_jitter = max_jitter
      @max_pages = max_pages

      require_secure_base_url!
      validate!
    end

    # Creates a Config from environment variables.
    #
    # Environment variables:
    # - FIZZY_BASE_URL: API base URL
    # - FIZZY_TIMEOUT: Request timeout in seconds
    # - FIZZY_MAX_RETRIES: Maximum retry attempts
    #
    # @return [Config]
    def self.from_env
      new(
        base_url: ENV.fetch("FIZZY_BASE_URL", DEFAULT_BASE_URL),
        timeout: ENV.fetch("FIZZY_TIMEOUT", DEFAULT_TIMEOUT).to_i,
        max_retries: ENV.fetch("FIZZY_MAX_RETRIES", DEFAULT_MAX_RETRIES).to_i
      )
    end

    # Loads configuration from a JSON file, with environment overrides.
    #
    # @param path [String] path to JSON config file
    # @return [Config]
    def self.from_file(path)
      data = JSON.parse(File.read(path))
      config = new(
        base_url: data["base_url"] || DEFAULT_BASE_URL,
        timeout: data["timeout"] || DEFAULT_TIMEOUT,
        max_retries: data["max_retries"] || DEFAULT_MAX_RETRIES
      )
      config.load_from_env
      config
    rescue Errno::ENOENT
      from_env
    end

    # Loads environment variable overrides into this config.
    # @return [self]
    def load_from_env
      @base_url = normalize_url(ENV["FIZZY_BASE_URL"]) if ENV["FIZZY_BASE_URL"]
      @timeout = ENV["FIZZY_TIMEOUT"].to_i if ENV["FIZZY_TIMEOUT"]
      @max_retries = ENV["FIZZY_MAX_RETRIES"].to_i if ENV["FIZZY_MAX_RETRIES"]
      require_secure_base_url!
      validate!
      self
    end

    # Returns the default global config directory.
    # @return [String]
    def self.global_config_dir
      config_dir = ENV["XDG_CONFIG_HOME"] || File.join(Dir.home, ".config")
      File.join(config_dir, "fizzy")
    end

    private

    def validate!
      raise ArgumentError, "timeout must be positive" unless @timeout.is_a?(Numeric) && @timeout > 0
      raise ArgumentError, "max_retries must be non-negative" unless @max_retries.is_a?(Integer) && @max_retries >= 0
      raise ArgumentError, "max_pages must be positive" unless @max_pages.is_a?(Integer) && @max_pages > 0
    end

    def normalize_url(url)
      url&.chomp("/")
    end

    # The base URL must be https, unless it is on localhost or a listed
    # development host. Run at construction and again when load_from_env
    # replaces the base URL; the hosts are the ones this config was built
    # with, never the environment's.
    def require_secure_base_url!
      unless Fizzy::Security.permits_cleartext?(@base_url, @development_http_hosts)
        Fizzy::Security.require_https!(@base_url, "base URL")
      end
    end

    def normalize_development_http_hosts(hosts)
      if hosts.nil?
        [].freeze
      elsif hosts.is_a?(String) || !hosts.is_a?(Enumerable)
        raise Fizzy::UsageError.new("development_http_hosts must be a list of host names, not a #{hosts.class}")
      else
        hosts.map { |entry| normalize_development_http_host(entry) }.uniq.freeze
      end
    end

    def normalize_development_http_host(entry)
      if entry.is_a?(String) && entry.match?(DEVELOPMENT_HOST)
        entry.downcase.freeze
      else
        raise Fizzy::UsageError.new(
          "development_http_hosts entry must be a bare host name (no scheme, port, path, userinfo or wildcard): " \
          "#{Fizzy::Security.truncate(entry.inspect)}"
        )
      end
    end
  end
end
