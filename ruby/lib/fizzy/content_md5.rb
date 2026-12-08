# frozen_string_literal: true

require "digest"

module Fizzy
  # Content-MD5 (RFC 1864): the base64 of a body's 16-byte MD5 (RFC 1321),
  # padded. Active Storage's direct-upload create takes it as
  # +blob.checksum+, and the storage PUT sends it as Content-MD5, so the
  # one-call upload ({Services::UploadsExtensions#upload}) hashes every source
  # before its create. Ruby's standard library always carries MD5
  # (+Digest::MD5+), so there is no fallback implementation here.
  #
  # Incremental: feed it chunks of any size, one byte included.
  #
  # @example
  #   md5 = Fizzy::ContentMD5.new
  #   md5 << "hello " << "upload"
  #   md5.base64digest # => "u5DT3gEmPtJ7lZyy7/An+Q=="
  class ContentMD5
    # How much of a stream {.of_io} reads at a time.
    CHUNK_SIZE = 64 * 1024

    # The Content-MD5 of a String's bytes.
    # @param data [String]
    # @return [String]
    def self.of(data)
      Digest::MD5.base64digest(data.b)
    end

    # The Content-MD5 of what +io+ yields from where it stands to its end,
    # read in {CHUNK_SIZE} chunks; +io+ is left open. Also answers how many
    # bytes it read.
    # @param io [#read]
    # @return [Array(String, Integer)] the digest and the byte count
    def self.of_io(io)
      md5 = new
      while (chunk = io.read(CHUNK_SIZE))
        break if chunk.empty?

        md5 << chunk
      end
      [ md5.base64digest, md5.bytesize ]
    end

    # @return [Integer] bytes fed so far
    attr_reader :bytesize

    def initialize
      @digest = Digest::MD5.new
      @bytesize = 0
    end

    # Feeds +chunk+'s bytes.
    # @param chunk [String]
    # @return [self]
    def update(chunk)
      @digest.update(chunk)
      @bytesize += chunk.bytesize
      self
    end
    alias << update

    # The base64 of the digest of everything fed so far.
    # @return [String]
    def base64digest
      @digest.base64digest
    end
  end
end
