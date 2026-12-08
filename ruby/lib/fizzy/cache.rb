# frozen_string_literal: true

require "digest"
require "json"
require "fileutils"
require "securerandom"

module Fizzy
  # ETag-based HTTP cache for GET requests (file-based, opt-in): the SDK
  # store of basecamp-sdk SPEC §17 "ETag Caching". Give one to
  # {Client#initialize} as +cache:+.
  #
  # An entry is keyed on the URL and +identity+: the headers the SDK builds
  # the request with, every credential the client's auth strategy sets
  # (Authorization, Cookie, any other) among them, each by name and value, so
  # two identities the strategy tells apart, a token and a cookie session
  # among them, never share one (SPEC §17 "Cache Key"). A credential a
  # Faraday middleware adds below the SDK is not part of it.
  # It keeps the response's ETag and body with its Link, X-Total-Count and
  # final URL, so a walk answered from the store resolves its pages as the
  # network walk would. The files hold response bodies, so their modes keep
  # them private to the user the process runs as, as the Go and Rust stores
  # keep theirs: the directory is created 0700 (and an existing one the
  # process owns loses its group and other bits, if it can, keeping the
  # owner's), and every entry is created 0600
  # before a byte of it is written. Modes are all it sets: an ACL the
  # directory inherits still applies, and on Windows, where modes do not
  # restrict other users, the directory's ACL is what keeps it private.
  #
  # Give it a directory of its own under the user's home, not a shared one
  # such as /tmp: {#clear} and eviction remove every +*.json+ in it. Not
  # Go's or Rust's cache directory either (+~/.cache/fizzy+ by default),
  # whose +etags.json+ this store would count and clear.
  #
  # Thread-safe within one object: {#store}'s compare-and-set, {#invalidate}
  # and {#clear} share its lock. Share one object per directory within a
  # process; two objects, or two processes, over one directory each hold
  # their own lock and are not guarded against each other.
  #
  # @example
  #   cache = Fizzy::Cache.new(dir: File.join(Dir.home, ".cache", "fizzy", "ruby"))
  #   client = Fizzy::Client.new(config: config, token_provider: provider, cache: cache)
  class Cache
    # @param dir [String] directory for cache files
    # @param max_entries [Integer] maximum cache entries before eviction
    def initialize(dir:, max_entries: 1000)
      @dir = dir
      @max_entries = max_entries
      @lock = Mutex.new
      FileUtils.mkdir_p(@dir, mode: 0o700)
      make_private(@dir)
    end

    # Returns cached response headers for conditional request.
    # @param url [String] the request URL
    # @param identity [Hash{String => String}] the request's credential headers
    # @return [Hash, nil] headers with If-None-Match if cached
    def conditional_headers(url, identity: {})
      entry = entry(url, identity: identity)
      return nil unless entry

      { "If-None-Match" => entry["etag"] }
    end

    # The stored entry: "etag", "body", "link", "total_count" and "url" (the
    # final URL that answered), or nil.
    # @param url [String] the request URL
    # @param identity [Hash{String => String}] the request's credential headers
    # @return [Hash, nil]
    def entry(url, identity: {})
      read_entry(url, identity)
    end

    # Stores a response in the cache.
    # @param url [String] the request URL
    # @param etag [String] the ETag header value
    # @param body [String] the response body
    # @param identity [Hash{String => String}] the request's credential headers
    # @param link [String, nil] the response's Link header
    # @param total_count [String, nil] the response's X-Total-Count header
    # @param final_url [String, nil] the URL that answered, after any redirect
    # @param over [Hash, nil] compare-and-set: write only while the stored
    #   entry is still this one ({#entry}'s earlier answer), so a 304's merge
    #   never brings back an entry removed or replaced since it was read
    # @return [Boolean] whether it was written
    def store(url, etag:, body:, identity: {}, link: nil, total_count: nil, final_url: nil, over: nil)
      return false if etag.nil? || etag.empty?

      @lock.synchronize do
        return false if over && read_entry(url, identity) != over

        # Only a write that adds an entry makes room: replacing one (a 304's
        # merge, a newer 200 for the same key) leaves the count as it was.
        evict_if_full unless File.exist?(entry_path(url, identity))
        write_entry(url, identity, etag: etag, body: body, link: link, total_count: total_count, final_url: final_url)
      end
    end

    # Writes to a temporary file in the same directory, then renames it over
    # the entry, so a concurrent reader sees the old entry or the new one,
    # never a partial file it would discard as corrupt.
    def write_entry(url, identity, etag:, body:, link:, total_count:, final_url:)
      entry = {
        "etag" => etag,
        "body" => body,
        "link" => link,
        "total_count" => total_count,
        "url" => final_url,
        "cached_at" => Time.now.to_i
      }

      path = entry_path(url, identity)
      tmp = "#{path}.#{SecureRandom.hex(8)}.tmp"
      begin
        File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(JSON.generate(entry)) }
        File.rename(tmp, path)
      ensure
        FileUtils.rm_f(tmp)
      end
      true
    end
    private :write_entry

    # Returns cached body if available.
    # @param url [String] the request URL
    # @param identity [Hash{String => String}] the request's credential headers
    # @return [String, nil] the cached body
    def get(url, identity: {})
      entry(url, identity: identity)&.dig("body")
    end

    # Invalidates a cache entry.
    # @param url [String] the request URL
    # @param identity [Hash{String => String}] the request's credential headers
    def invalidate(url, identity: {})
      @lock.synchronize { FileUtils.rm_f(entry_path(url, identity)) }
    end

    # Clears the entire cache.
    # Under the lock {#store} holds across its compare and rename, so a 304's
    # merge cannot pass its compare, wait out a clear, then write the old
    # entry back.
    def clear
      @lock.synchronize { Dir.glob(File.join(@dir, "*.json")).each { |f| FileUtils.rm_f(f) } }
    end

    private

    # Takes group and other access off a directory the process owns, made
    # before the store kept its files private (an entry written then is
    # 0644), so no other user reads those entries either. The owner's own
    # bits stay as they were. A directory another user owns is left
    # as it is: the process cannot change it, and it is not the store's.
    def make_private(dir)
      stat = File.stat(dir)
      File.chmod(stat.mode & 0o7700, dir) if stat.owned? && (stat.mode & 0o077) != 0
    rescue SystemCallError
      nil
    end

    # The URL, then one "name:value" line per credential header (names
    # lower-cased, sorted), hashed. With no credential, the URL alone. Never
    # logged: the file name is the hash.
    def entry_path(url, identity)
      lines = identity.map { |name, value| "#{name.to_s.downcase}:#{value}" }.sort
      key = Digest::SHA256.hexdigest(([ url ] + lines).join("\n"))
      File.join(@dir, "#{key}.json")
    end

    def read_entry(url, identity)
      path = entry_path(url, identity)
      return nil unless File.exist?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError
      File.delete(path)
      nil
    rescue SystemCallError, IOError
      nil
    end

    def evict_if_full
      entries = Dir.glob(File.join(@dir, "*.json"))
      return if entries.length < @max_entries

      # Evict oldest entries (by mtime)
      entries.sort_by { |f| File.mtime(f) }
             .first(entries.length - @max_entries + 1)
             .each { |f| File.delete(f) }
    end
  end
end
