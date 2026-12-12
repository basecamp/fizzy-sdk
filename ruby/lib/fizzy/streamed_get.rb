# frozen_string_literal: true

require "faraday"
require "net/http"

module Fizzy
  # One GET whose answer is handed over as it arrives and whose body the
  # caller pulls: each hop of the two-hop download (README "Downloads",
  # {Services::UploadsExtensions#download}). The request runs on a Faraday
  # connection in a thread of its own, through the connection's own
  # middleware and adapter, with Faraday's +on_data+ streaming the body.
  #
  # The body is read from the socket only while the caller waits for it.
  # Each chunk is handed over in exchange for one request for more, and the
  # thread does not return to the socket until the next request comes. So a
  # Net::HTTP timeout, which times each wait on the socket, runs only while
  # the caller is reading: time the caller spends between reads is not
  # counted, and the bytes the peer sent meanwhile wait in the socket.
  #
  # The head (status and headers) comes as soon as it is read when the
  # connection's Net::HTTP carries {NetHTTPHooks} (the SDK's own adapters do);
  # on any other adapter, with the first chunk of the body, or once the whole
  # answer is in when the adapter does not stream.
  #
  # Not thread-safe for concurrent reads; {#close} may come from any thread.
  # @api private
  class StreamedGet
    # What an answer says before its body.
    Head = Data.define(:status, :headers)

    # The thread-local key {NetHTTPHooks} reads: the StreamedGet the thread runs.
    CURRENT = :fizzy_streamed_get

    # Stops a drained body at its cap.
    class Stop < StandardError; end
    private_constant :Stop

    # Extended onto each Net::HTTP the SDK's own adapters build (the API
    # connection's and the storage hop's). Inert unless the thread runs a
    # StreamedGet: then the request goes out without the Accept: */* that
    # Net::HTTP adds to every request it builds (a download sends the
    # User-Agent and, on hop 1, the credential, nothing else), and the
    # answer's head is handed over as soon as it is read, before its body.
    module NetHTTPHooks
      def request(req, body = nil, &block)
        get = Thread.current[CURRENT]
        if get && block
          req.delete("Accept")
          super(req, body) do |response|
            # A body cut short of its Content-Length is a failure, not the
            # end of the file (Net::HTTP ignores the early EOF by default).
            response.ignore_eof = false
            get.headed_from(response)
            block.call(response)
          end
        else
          super
        end
      end
    end

    # A proc that ends +thread+, for a finalizer: it holds the thread, not the
    # StreamedGet.
    def self.reaper(thread)
      proc { thread.kill }
    end

    # @param connection [Faraday::Connection]
    # @param url [String] the absolute URL, sent as given
    # @param headers [Hash{String => String}] the request's headers
    # @param failure [#call] called with (exception, headed): the error a
    #   transport failure raises to the caller, headed telling whether the
    #   head had come
    # @param params_encoder [#encode, #decode, nil] the query's encoder, when
    #   not the connection's
    # @param context [Hash, nil] merged into the request's Faraday context
    def initialize(connection, url, headers, failure:, params_encoder: nil, context: nil)
      @failure = failure
      @events = Queue.new
      @wants = Queue.new
      @headed = false
      @streamed = false
      @credit = false
      @mode = nil
      @pending = nil
      @asked = false
      @done = false
      @closed = false
      @thread = Thread.new { produce(connection, url, headers, params_encoder, context) }
      @thread.report_on_exception = false
    end

    # Waits for the answer's head.
    # @return [Array(Head, nil), Array(nil, Exception)] the head, or the
    #   failure that came first
    def head
      kind, value, headed = @events.pop
      kind == :head ? [ value, nil ] : [ nil, @failure.call(value, headed) ]
    end

    # Hands the body over to {#next_chunk}.
    def stream!
      @wants << :stream
    end

    # Reads the body to its end or +limit+ bytes, whichever is first, and
    # closes. A failure while reading it ends it.
    # @return [String] the bytes read
    def drain(limit)
      @wants << [ :drain, limit ]
      @thread.join
      @collected.to_s
    ensure
      close
    end

    # The body's next bytes, read from the socket now if none are waiting.
    # @return [String, nil] a nonempty binary String, or nil at the end
    # @raise [Exception] the mapped failure; IOError once closed
    def next_chunk
      chunk = nil
      until chunk || @done
        raise IOError, "closed stream" if @closed

        # Asked once per chunk: a read cut short (Timeout.timeout,
        # Thread#raise) has already asked, and the next takes its answer.
        @wants << :more unless @asked
        @asked = true
        kind, value, headed = @events.pop
        @asked = false
        case kind
        when :chunk then chunk = value
        when :done then @done = true
        when :closed then raise IOError, "closed stream"
        when :error
          @done = true
          raise @failure.call(value, headed), cause: nil
        end
      end
      chunk
    end

    # Ends the request: the thread is killed wherever it is (waiting for the
    # caller or on the socket), and Net::HTTP closes the connection on its
    # way out. A read waiting in another thread raises IOError. Idempotent.
    # @return [nil]
    def close
      unless @closed
        @closed = true
        @thread.kill
        @thread.join(1)
        @events << [ :closed ]
      end
      nil
    end

    # @return [Proc] {.reaper} for this request's thread
    def reaper
      StreamedGet.reaper(@thread)
    end

    # The head of a Net::HTTPResponse, from {NetHTTPHooks}.
    # @api private
    def headed_from(response)
      headers = {}
      response.each_header { |name, value| headers[name] = value }
      headed(response.code, headers)
    end

    private

    def produce(connection, url, headers, params_encoder, context)
      Thread.current[CURRENT] = self
      status, answered_headers, body = answer(connection, url, headers, params_encoder, context)
      headed(status, answered_headers)
      take_bytes(@streamed ? @pending.to_s : body.to_s)
      @events << [ :done ]
    rescue Stop
      @events << [ :done ]
    rescue Exception => e # rubocop:disable Lint/RescueException -- handed to the caller's thread, whatever it is
      @events << [ :error, e, @headed ]
    end

    # [status, headers, body] once the request is done. A status error
    # raise_error raised on an answer the adapter didn't stream (so no head
    # came) is that answer.
    def answer(connection, url, headers, params_encoder, context)
      response = connection.run_request(:get, nil, nil, headers) do |req|
        req.options.params_encoder = params_encoder if params_encoder
        req.url(url)
        req.options.on_data = proc { |chunk, _received, env| take(chunk, env) }
        req.options.context = (req.options.context || {}).merge(context) if context
      end
      [ response.status, response.headers, response.body ]
    rescue Faraday::Error => e
      raise unless !@headed && e.response.is_a?(Hash) && e.response[:status]

      [ e.response[:status], e.response[:headers], e.response[:body] ]
    end

    # A chunk from on_data. The head comes with it when no hook delivered it
    # first; a Faraday that passes no env holds the chunks until the answer
    # is in.
    def take(chunk, env)
      @streamed = true
      if !@headed && env.respond_to?(:status) && env.status
        headed(env.status, env.response_headers)
      end
      if @headed
        take_bytes(chunk)
      else
        (@pending ||= +"".b) << chunk
      end
    end

    # Hands the head over, once, and waits for what to do with the body:
    # stream it (and wait for the first read before touching the socket), or
    # drain it.
    def headed(status, headers)
      unless @headed
        @headed = true
        @events << [ :head, Head.new(status: status.to_i, headers: Faraday::Utils::Headers.new.update(headers || {})) ]
        choice = @wants.pop
        if choice == :stream
          @mode = :stream
          await_credit
        else
          @mode = :drain
          @limit = choice.last
          @collected = +"".b
        end
      end
    end

    # Bytes of the body: handed over in exchange for the read that asked,
    # then the next read is waited for before the socket is read again; or
    # collected, to the cap.
    def take_bytes(bytes)
      if bytes.empty?
        nil
      elsif @mode == :stream
        @events << [ :chunk, bytes.b ]
        @credit = false
        await_credit
      else
        @collected << bytes.byteslice(0, @limit - @collected.bytesize)
        raise Stop if @collected.bytesize >= @limit
      end
    end

    def await_credit
      unless @credit
        @wants.pop
        @credit = true
      end
    end
  end
end
