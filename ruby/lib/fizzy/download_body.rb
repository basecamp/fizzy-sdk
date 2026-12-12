# frozen_string_literal: true

module Fizzy
  # The bytes of a {DownloadResult}, read as they arrive: an IO-like reader
  # over the download's open connection (README "Downloads"). It reads the
  # way an IO does (#read, #readpartial, #eof?, #close), so it can be handed
  # to anything that takes one: +IO.copy_stream(result.body, path)+ writes
  # the file without holding it in memory.
  #
  # The connection stays open until the body is closed or read to its end;
  # close it either way ({Services::UploadsExtensions#download}'s block form
  # does). A body dropped unclosed has its connection ended when it is
  # garbage-collected.
  #
  # Bytes are read from the socket only while a read waits for them, so time
  # spent between reads is the caller's: the storage hop's stall bound counts
  # none of it. A stall while reading raises the retryable
  # {Fizzy::NetworkError} naming the phase; a read on a closed body, or one
  # waiting while another thread closes it, raises IOError, as an IO does.
  # Reads return binary Strings. Not for concurrent reads from several
  # threads, as an IO isn't; closing from another thread is fine.
  class DownloadBody
    # A body held whole: an app executor's answer, which arrives as a String.
    # @api private
    class Bytes
      def initialize(bytes)
        @bytes = bytes.to_s.b
      end

      def next_chunk
        chunk = @bytes.empty? ? nil : @bytes
        @bytes = +""
        chunk
      end

      def close
        nil
      end
    end

    # @param source [#next_chunk, #close] the chunks: nonempty Strings, then
    #   nil at the end
    # @api private
    def initialize(source)
      @source = source
      @buffer = +"".b
      @eof = false
      @closed = false
      ObjectSpace.define_finalizer(self, source.reaper) if source.respond_to?(:reaper)
    end

    # Reads as IO#read does: with no length, everything up to the end ("" at
    # the end); with a length, up to that many bytes, waiting until it has
    # them or the end comes (nil at the end).
    # @param length [Integer, nil]
    # @param outbuf [String, nil] replaced by what was read, when given
    # @return [String, nil]
    def read(length = nil, outbuf = nil)
      check_open
      raise ArgumentError, "negative length #{length} given" if length&.negative?

      fill while !@eof && (length.nil? || @buffer.bytesize < length)
      data = if length.nil?
        take(@buffer.bytesize)
      elsif length.zero?
        +"".b
      elsif @buffer.empty?
        nil
      else
        take(length)
      end
      outbuf&.replace(data.to_s)
      data && outbuf ? outbuf : data
    end

    # Reads as IO#readpartial does: what has arrived, up to +maxlen+ bytes,
    # waiting only when nothing has.
    # @param maxlen [Integer]
    # @param outbuf [String, nil] replaced by what was read, when given
    # @return [String]
    # @raise [EOFError] at the end
    def readpartial(maxlen, outbuf = nil)
      check_open
      raise ArgumentError, "negative length #{maxlen} given" if maxlen.negative?

      data = if maxlen.zero?
        +"".b
      else
        fill if @buffer.empty? && !@eof
        raise EOFError, "end of file reached" if @buffer.empty?

        take(maxlen)
      end
      outbuf ? outbuf.replace(data) : data
    end

    # Yields each chunk as it arrives, to the end.
    # @yieldparam chunk [String]
    # @return [Enumerator, nil] an Enumerator without a block
    def each_chunk
      if block_given?
        yield take(@buffer.bytesize) until eof?
        nil
      else
        to_enum(:each_chunk)
      end
    end

    # Whether the end has come, waiting for the next chunk when none is
    # buffered.
    # @return [Boolean]
    def eof?
      check_open
      fill if @buffer.empty? && !@eof
      @buffer.empty?
    end
    alias eof eof?

    # Ends the download: closes its connection, read or not. Idempotent.
    # @return [nil]
    def close
      unless @closed
        @closed = true
        @source.close
      end
      nil
    end

    # @return [Boolean]
    def closed?
      @closed
    end

    private

    def check_open
      raise IOError, "closed stream" if @closed
    end

    def fill
      chunk = @source.next_chunk
      chunk ? @buffer << chunk : @eof = true
    end

    def take(length)
      data = @buffer.byteslice(0, length)
      @buffer = @buffer.byteslice(length..) || +"".b
      data
    end
  end
end
