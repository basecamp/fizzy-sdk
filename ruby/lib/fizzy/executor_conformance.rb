# frozen_string_literal: true

require "digest"
require "socket"
require "stringio"
require "timeout"

module Fizzy
  # The executor conformance suite (basecamp-sdk SPEC §13 "Request Executor",
  # "Executor conformance"): what an app runs against its own executor to check it keeps
  # the seam's contract. No test framework and nothing from this repository:
  # it starts a loopback HTTP server on 127.0.0.1, runs each case through the
  # executor (and through a {Client} built on it, for the mapping cases) and
  # returns a {Report}.
  #
  # The executor must send to the URL it is given (an http://127.0.0.1 URL
  # here). The request's headers are the complete set: it sets each one,
  # never appending to a value its own stack adds, and may add headers the
  # request does not carry, Authorization included. Accept and Content-Type
  # must arrive unchanged; User-Agent may be replaced by the app's own,
  # ideally with the SDK's token appended, but must arrive once. Upload
  # progress is checked only for an executor that declares it
  # ({Executor.supports_upload_progress?}). A response the executor marks
  # +not_modified+ must be one the origin answered 304, carrying the stored
  # 200; the mark is never required.
  #
  # @example In an app's test
  #   report = Fizzy::ExecutorConformance.run(MyExecutor.new)
  #   raise report.to_s unless report.passed?
  module ExecutorConformance
    # The case names, in the order they run.
    CASES = %w[
      sends-as-given statuses-pass-through non-idempotent-once cache-miss revalidation streaming-body cancellation
      errors-pass-through not-modified
    ].freeze

    # One case's outcome.
    Result = Data.define(:name, :passed, :message) do
      def passed?
        passed
      end

      def to_s
        passed ? "PASS #{name}" : "FAIL #{name}: #{message}"
      end
    end

    # Every case's outcome.
    class Report
      # @return [Array<Result>]
      attr_reader :results

      def initialize(results)
        @results = results.freeze
      end

      # @return [Boolean] whether every case passed
      def passed?
        results.all?(&:passed?)
      end

      # @return [Array<Result>]
      def failures
        results.reject(&:passed?)
      end

      # @param name [String]
      # @return [Result, nil]
      def [](name)
        results.find { |result| result.name == name }
      end

      def to_s
        results.map(&:to_s).join("\n")
      end
    end

    # Raised inside a case to fail it with a message.
    class CaseFailed < StandardError; end

    STREAM_LENGTH = 1024 * 1024
    REVALIDATED_ID = 4242
    # The not-modified case's resource, which it executes directly.
    PROBED_ID = 4243
    PROBED_BODY = %({"id":"#{PROBED_ID}","name":"Probed"})
    # The not-modified case's cache-only probe's resource, primed, read
    # cache-only, then read network-only.
    CACHE_ONLY_PROBED_ID = 4244
    CACHE_ONLY_PROBED_BODY = %({"id":"#{CACHE_ONLY_PROBED_ID}","name":"Probed cache-only"})
    # The not-modified case's changed probe's resource: primed with ETag
    # "v4", then changed at the server to another body with ETag "v5" and
    # read network-only.
    CHANGED_PROBED_ID = 4245
    CHANGED_PROBED_BODIES = {
      %("v4") => %({"id":"#{CHANGED_PROBED_ID}","name":"Before the change"}),
      %("v5") => %({"id":"#{CHANGED_PROBED_ID}","name":"After the change"})
    }.freeze
    # How long the cancellation case waits for the held request to arrive,
    # and for the cancelled call to return.
    ARRIVAL_LIMIT = 5

    # The cancellation case's own: like Timeout.timeout's, not a StandardError.
    class Cancelled < Exception # rubocop:disable Lint/InheritException -- a cancellation, not an error
    end

    # The errors-pass-through case's own error: a type no executor or SDK
    # code can know, so only the instance the suite raised can match.
    class PrivateExecutorError < StandardError; end
    private_constant :PrivateExecutorError
    STATUSES = [ 304, 401, 403, 404, 422, 429, 500, 503 ].freeze
    EXPECTED_CODES = {
      304 => ErrorCode::API, 401 => ErrorCode::AUTH, 403 => ErrorCode::FORBIDDEN, 404 => ErrorCode::NOT_FOUND,
      422 => ErrorCode::VALIDATION, 429 => ErrorCode::RATE_LIMIT, 500 => ErrorCode::API, 503 => ErrorCode::API
    }.freeze

    # Runs the suite.
    # @param executor [#call] the executor under test
    # @param cases [Array<String>] a subset of {CASES} to run
    # @param case_timeout [Numeric] seconds a single case may take before it fails
    # @return [Report]
    def self.run(executor, cases: CASES, case_timeout: 30)
      unknown = cases - CASES
      raise UsageError.new("unknown executor conformance cases: #{unknown.join(", ")}") if unknown.any?

      server = LoopbackServer.new
      begin
        Report.new(cases.map { |name| run_case(name, executor, server, case_timeout) })
      ensure
        server.stop
      end
    end

    # @api private
    def self.run_case(name, executor, server, case_timeout)
      Timeout.timeout(case_timeout) { Cases.new(executor, server).public_send(name.tr("-", "_")) }
      Result.new(name: name, passed: true, message: nil)
    rescue CaseFailed => e
      Result.new(name: name, passed: false, message: e.message)
    rescue Timeout::Error
      Result.new(name: name, passed: false, message: "did not finish within #{case_timeout}s")
    rescue StandardError => e
      Result.new(name: name, passed: false, message: "raised #{e.class}: #{e.message}")
    end

    # The cases, one method each. Each raises CaseFailed to fail.
    # @api private
    class Cases
      def initialize(executor, server)
        @executor = executor
        @server = server
      end

      def sends_as_given
        headers = {
          "User-Agent" => Http::USER_AGENT, "Accept" => "application/json", "Content-Type" => "application/json",
          "X-Conformance-Caller" => "caller-value"
        }
        body = '{"hello":"world"}'
        path = "/echo/sends-as-given?a=1&b=two"
        response = @executor.call(request("POST", path, headers: headers,
          body: RequestBody.bytes(body, content_type: "application/json"), idempotent: false))

        seen = @server.requests_for("/echo/sends-as-given")
        check(seen.size == 1, "the server saw #{seen.size} requests, expected 1")
        sent = seen.first
        check(sent[:method] == "POST", "the server saw method #{sent[:method]}, expected POST")
        check(sent[:target] == path, "the server saw #{sent[:target].inspect}, expected #{path.inspect}")
        # The request's headers are the complete set: the executor sets each,
        # never appends to one its own stack also adds. Appending shows up as a
        # second header line or, where the stack folds them, a second value on
        # one line.
        # Accept and Content-Type arrive unchanged. User-Agent may be the
        # app's own (better still with the SDK's token appended), but once.
        %w[Accept Content-Type].each do |name|
          seen_values = values_of(sent, name)
          check(seen_values == [ headers.fetch(name) ],
            "the server saw #{name} as #{seen_values.inspect}, expected exactly once, as " \
            "#{headers.fetch(name).inspect} (set the request's headers; do not append to your stack's own)")
        end
        agents = values_of(sent, "User-Agent")
        check(agents.size == 1 && !agents.first.empty? && !folded?(agents.first),
          "the server saw User-Agent as #{agents.inspect}, expected exactly once (set it, to the request's " \
          "or your app's own with the SDK's token appended; never add a second)")
        headers.except("User-Agent").each do |name, value|
          check(sent[:headers][name.downcase] == value,
            "the server saw #{name}: #{sent[:headers][name.downcase].inspect}, expected #{value.inspect}")
        end
        check(sent[:body] == body, "the server saw body #{sent[:body].inspect}, expected #{body.inspect}")

        check(status_of(response) == 201, "the response status was #{status_of(response).inspect}, expected 201")
        reply = header_of(response, "X-Conformance-Reply")
        check(reply == "reply-value", "the response's X-Conformance-Reply was #{reply.inspect}, expected \"reply-value\"")
        check(response.body.to_s == "echo-body", "the response body was #{response.body.to_s[0, 80].inspect}, expected \"echo-body\"")
      end

      def statuses_pass_through
        STATUSES.each do |status|
          response = @executor.call(request("GET", "/status/#{status}", idempotent: false))
          check(status_of(response) == status, "#{status} came back as status #{status_of(response).inspect}")
          if status == 429
            check(header_of(response, "Retry-After") == "1", "429 came back without its Retry-After")
          end
        end

        client, calls = counted_client
        STATUSES.each do |status|
          calls.clear
          error = capture { client.get("/status/#{status}") }
          check(calls.size == 1, "a client call answered #{status} made #{calls.size} executes, expected 1")
          # A 304 is api_error: the client sent no validator of its own.
          expected = EXPECTED_CODES.fetch(status)
          check(error.is_a?(Fizzy::Error) && error.code == expected,
            "a client call answered #{status} gave #{describe(error)}, expected #{expected}")
          check(error.respond_to?(:http_status) && error.http_status == status,
            "a client call answered #{status} gave an error carrying http_status " \
            "#{error.respond_to?(:http_status) ? error.http_status.inspect : 'none'}, expected #{status}")
          check(error.retry_after == 1, "a client call answered 429 lost its Retry-After") if status == 429
        end
      end

      def non_idempotent_once
        response = @executor.call(request("POST", "/count/non-idempotent", headers: json_headers,
          body: RequestBody.bytes("{}", content_type: "application/json"), idempotent: false))
        check(status_of(response) == 503, "the 503 came back as #{status_of(response).inspect}")
        hits = @server.requests_for("/count/non-idempotent").size
        check(hits == 1, "a non-idempotent request answered 503 reached the server #{hits} times, expected 1")

        client, calls = counted_client
        error = capture { client.get("/count/idempotent") }
        check(calls.size == 1, "a client GET answered 503 made #{calls.size} executes, expected 1")
        check(error.is_a?(Fizzy::Error) && error.code == ErrorCode::API && error.http_status == 503,
          "a client GET answered 503 gave #{describe(error)}, expected api_error 503")
      end

      # An executor may answer a cache-only request from its own store without
      # sending it. One it does send must still say only-if-cached: sent
      # without it, the origin answers the full read, and a miss reported
      # over that answer hides a request the caller said never to make.
      def cache_miss
        outcome = capture do
          @executor.call(request("GET", "/fresh/direct", headers: { "Cache-Control" => "only-if-cached" },
            idempotent: true))
        end
        miss = outcome.is_a?(Executor::CacheMiss) || (!outcome.is_a?(Exception) && status_of(outcome) == 504)
        check(miss, "an only-if-cached GET for a URL never fetched gave #{describe(outcome)}, " \
          "expected Fizzy::Executor::CacheMiss or a 504")
        direct = @server.requests_for("/fresh/direct").size
        check(direct <= 1, "an only-if-cached GET to /fresh/direct reached the server #{direct} times; " \
          "a cache miss is never retried")
        check_only_if_cached("/fresh/direct")

        client, calls = counted_client
        options = RequestOptions.new(headers: { "Cache-Control" => "only-if-cached" })
        error = capture { client.get("/fresh/client", request_options: options) }
        check(calls.size == 1, "a cache-only client call made #{calls.size} executes, expected 1")
        check(error.is_a?(Fizzy::Error) && error.code == ErrorCode::CACHE_MISS && !error.retryable?,
          "a cache-only client call gave #{describe(error)}, expected cache_miss, not retryable")
        hits = @server.requests_for("/fresh/client").size
        check(hits <= 1, "a cache-only client call reached the server #{hits} times; a cache miss is never retried")
        check_only_if_cached("/fresh/client")
      end

      # The server answers the read with 200 and ETag "v1", and the same read
      # carrying If-None-Match: "v1" with a bare 304. The client sent no
      # validator, so both reads must come back as the body: an executor that
      # revalidates resolves the 304 from its own store, and one that hands
      # the raw 304 back fails.
      def revalidation
        client, calls = counted_client
        reads = Array.new(2) { capture { client.boards.get(account_id: "1", board_id: REVALIDATED_ID.to_s) } }
        reads.each_with_index do |read, index|
          check(read.is_a?(Hash) && read["name"] == "Revalidated",
            "read #{index + 1} of a revalidated resource gave #{describe(read)}, expected its body " \
            "(an executor that sends If-None-Match must answer the 304 with its stored 200; a raw 304 is api_error)")
        end
        check(calls.size == 2, "two client reads made #{calls.size} executes, expected 2")
        sent = calls.map { |request| request.header("If-None-Match") }.compact
        check(sent.empty?, "the SDK sent If-None-Match #{sent.inspect}; it sends no validator of its own")
      end

      def streaming_body
        data = (0..255).map(&:chr).join.b * (STREAM_LENGTH / 256)
        reports = []
        body = RequestBody.stream(length: STREAM_LENGTH, content_type: "application/octet-stream",
          on_progress: ->(sent, total) { reports << [ sent, total ] }) { StringIO.new(data) }
        headers = { "User-Agent" => Http::USER_AGENT, "Accept" => "application/json",
                    "Content-Type" => "application/octet-stream" }
        response = @executor.call(request("POST", "/upload/streaming", headers: headers, body: body, idempotent: false))
        check(status_of(response) == 200, "the upload came back as #{status_of(response).inspect}")

        seen = @server.requests_for("/upload/streaming")
        check(seen.size == 1, "the server saw #{seen.size} uploads, expected 1")
        received = seen.first[:body]
        check(received.bytesize == STREAM_LENGTH, "the server received #{received.bytesize} bytes, expected #{STREAM_LENGTH}")
        check(Digest::SHA256.digest(received) == Digest::SHA256.digest(data), "the bytes arrived changed or out of order")
        # Progress is a declared capability (Executor.supports_upload_progress?):
        # checked only when the executor says it reports.
        if Executor.supports_upload_progress?(@executor)
          check(reports.any?, "the executor declares supports_upload_progress? and never called on_progress")
          check(reports.last.first == STREAM_LENGTH,
            "the last progress report said #{reports.last.first} bytes sent, expected #{STREAM_LENGTH}")
        end
      end

      # Cancels only once the server has the request: a call cancelled before
      # its request is on the wire proves nothing about the executor's
      # transport. The cancellation is Ruby's own, Thread#raise with an
      # exception outside StandardError (as Timeout.timeout's is), and must
      # come back unwrapped. The cancelled request must also end at the server
      # while it still holds the reply: an executor that hands the caller its
      # cancellation but leaves the send running behind it keeps the
      # connection, and whatever the request does, going. Every held exchange
      # that arrived must end, not just one: an executor that sent the request
      # twice and cancelled one send leaves the other running. The replies are
      # released only after that verdict, so such a send can still finish.
      def cancellation
        client, = counted_client
        worker = Thread.new do
          client.get("/hold")
        rescue Exception => e # rubocop:disable Lint/RescueException -- the outcome under test
          e
        end
        begin
          arrived = arrived?("/hold")
          worker.raise(Cancelled) if arrived
          outcome = worker.join(ARRIVAL_LIMIT) ? worker.value : :still_running
          worker.kill if outcome == :still_running
          ended = arrived && within(ARRIVAL_LIMIT) { @server.open_holds("/hold").zero? }
        ensure
          @server.release_held
        end
        check(arrived, "the held request never reached the server within #{ARRIVAL_LIMIT}s, so there was no " \
          "call in flight to cancel (send the request over the network to the URL given)")
        check(outcome.is_a?(Cancelled),
          "cancelling a call held by the server gave #{describe(outcome)}, expected the cancellation " \
          "(#{Cancelled}, raised into the calling thread) propagated unwrapped")
        check(ended, "cancelling a call held by the server left the request open at the server for " \
          "#{ARRIVAL_LIMIT}s (end every exchange the call sent when the caller's thread is cancelled; do not leave " \
          "one running detached)")
      end

      # The SDK side of the seam (SPEC §13 "The executor's own errors are the
      # app's"): a client on an executor that raises an error of the suite's
      # own type surfaces that same instance, not wrapped, copied or
      # re-rendered. The suite supplies the raising executor, so the app's
      # executor is not called; this checks the SDK version the app links.
      def errors_pass_through
        thrown = PrivateExecutorError.new("the suite's own executor error")
        raising = ->(_request) { raise thrown }
        client = Client.new(config: config, executor: raising)
        outcome = capture { client.boards.get(account_id: "1", board_id: "1") }
        check(outcome.equal?(thrown),
          "a client call whose executor raised #{thrown.class} gave #{describe(outcome)}, expected that same " \
          "instance, unwrapped")
      end

      # basecamp-sdk SPEC §13 "Revalidated responses": a resource whose
      # server answers 200 with ETag "v2", and a bare 304 to If-None-Match:
      # "v2", is executed twice directly. A response marked not_modified must
      # be one the origin answered 304 during that execute, carrying the
      # stored 200. The flag is never required: an unmarked response passes.
      #
      # Then a second resource is primed with one ordinary read and read again
      # cache-only, as the SDK sends a CachePolicy::CACHE_ONLY call. Whatever
      # answers it (the executor's own store, or a miss) never asked the
      # origin, and the server answers only-if-cached 504, so no answer to it
      # may be marked not_modified.
      #
      # Last, that resource is read network-only, as the SDK sends a
      # CachePolicy::NETWORK_ONLY call (the policy observe's network pass
      # uses): that read must ask the origin, so an answer marked not_modified
      # must be the stored 200 for a 304 the server sent during it, never a
      # local hit or a fresh 200.
      #
      # Then a third resource is primed with ETag "v4", changed at the server
      # to another body with ETag "v5", and read network-only. The server
      # answers that read 200 with the new body, If-None-Match: "v4" or not,
      # so an executor that sends its stored validator and marks every
      # network-only success (passing the read above on a genuine 304) fails
      # here.
      def not_modified
        2.times { |index| probe_revalidation("probe #{index + 1}", "/1/boards/#{PROBED_ID}.json", PROBED_BODY) }
        cache_only_path = "/1/boards/#{CACHE_ONLY_PROBED_ID}.json"
        probe_revalidation("the cache-only probe's priming read", cache_only_path, CACHE_ONLY_PROBED_BODY)
        probe_revalidation("the cache-only probe", cache_only_path, CACHE_ONLY_PROBED_BODY,
          headers: { "Cache-Control" => "only-if-cached" },
          options: RequestOptions.new(values: { CachePolicy::KEY => CachePolicy::CACHE_ONLY }))
        probe_revalidation("the network-only probe", cache_only_path, CACHE_ONLY_PROBED_BODY,
          headers: { "Cache-Control" => "no-cache" },
          options: RequestOptions.new(values: { CachePolicy::KEY => CachePolicy::NETWORK_ONLY }))
        probe_changed_representation
      end

      private

      def probe_changed_representation
        path = "/1/boards/#{CHANGED_PROBED_ID}.json"
        before, after = CHANGED_PROBED_BODIES.values
        probe_revalidation("the changed probe's priming read", path, before)
        @server.change_representation
        probe_revalidation("the changed network-only probe", path, after,
          headers: { "Cache-Control" => "no-cache" },
          options: RequestOptions.new(values: { CachePolicy::KEY => CachePolicy::NETWORK_ONLY }))
      end

      # One direct execute of a probed resource. Unmarked, anything goes (a
      # cache miss included); marked not_modified, the server must have had a
      # request during it, and answered the last of them 304 (the status it
      # wrote, not one inferred from the request), and the response must be
      # the stored 200.
      def probe_revalidation(label, path, body, headers: {}, options: RequestOptions::EMPTY)
        before = @server.requests_for(path).size
        response = capture do
          @executor.call(request("GET", path, options: options,
            headers: { "User-Agent" => Http::USER_AGENT, "Accept" => "application/json" }.merge(headers)))
        end
        if !response.is_a?(Exception) && ExecutorResponse.not_modified?(response)
          seen = @server.requests_for(path).drop(before)
          check(seen.any?, "#{label} came back not_modified, but no request reached the server during it " \
            "(mark only a response the origin answered 304, never one the cache served by itself)")
          answered = seen.last[:status]
          check(answered == 304, "#{label} came back not_modified, but the server answered its last request " \
            "#{answered.inspect}, not 304 (mark only a response the origin answered 304)")
          check(status_of(response) == 200 && response.body.to_s == body,
            "#{label} came back not_modified as #{describe(response)} with body " \
            "#{response.body.to_s[0, 80].inspect}, expected the stored 200 with #{body.inspect}")
        end
      end

      def request(method, path, headers: {}, body: nil, idempotent: true, options: RequestOptions::EMPTY)
        ExecutorRequest.new(method: method, url: "#{@server.base_url}#{path}", headers: headers.freeze, body: body,
          idempotent: idempotent, request_options: options)
      end

      def json_headers
        { "User-Agent" => Http::USER_AGENT, "Accept" => "application/json", "Content-Type" => "application/json" }
      end

      # A client on the executor, and the list of the requests it hands the
      # executor.
      def counted_client
        calls = []
        executor = @executor
        counting = lambda do |request|
          calls << request
          executor.call(request)
        end
        [ Client.new(config: config, executor: counting), calls ]
      end

      # The suite's client configuration: a short base delay, so an executor
      # that honours a request's RetryPolicy spends little time retrying the
      # 5xx statuses the suite answers.
      def config
        Config.new(base_url: @server.base_url, base_delay: 0.01, max_jitter: 0.0)
      end

      # Whether a request for suffix reached the server within ARRIVAL_LIMIT.
      def arrived?(suffix)
        within(ARRIVAL_LIMIT) { @server.requests_for(suffix).any? }
      end

      # Whether the block turns true within limit seconds, polled.
      def within(limit)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
        sleep 0.01 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        yield
      end

      # Fails when a request to path reached the server without the
      # only-if-cached directive, on any of its Cache-Control lines.
      def check_only_if_cached(path)
        bare = @server.requests_for(path).reject do |sent|
          Http.only_if_cached?(values_of(sent, "Cache-Control").join(","))
        end
        check(bare.empty?, "a cache-only request to #{path} reached the server without only-if-cached " \
          "(answer it from your store, or send it with the request's Cache-Control as given)")
      end

      def values_of(sent, name)
        sent[:header_lines].select { |key, _| key == name.downcase }.map(&:last)
      end

      # Two values folded onto one line, "a, b": a comma outside a
      # parenthesised comment, which a single product list never has.
      def folded?(value)
        value.gsub(/\([^)]*\)/, "").include?(",")
      end

      def capture
        yield
      rescue StandardError => e
        e
      end

      def status_of(response)
        response.respond_to?(:status) ? response.status : nil
      end

      def header_of(response, name)
        headers = response.respond_to?(:headers) ? response.headers : nil
        headers&.find { |key, _| key.to_s.casecmp?(name) }&.last
      end

      def describe(value)
        case value
        when Fizzy::Error then "#{value.class} (#{value.code}, http_status #{value.http_status.inspect})"
        when Exception then "#{value.class}: #{value.message}"
        when nil then "nil"
        else
          status_of(value) ? "a #{status_of(value)} response" : value.class.to_s
        end
      end

      def check(condition, message)
        raise CaseFailed, message unless condition
      end
    end

    # A minimal HTTP/1.1 server on 127.0.0.1 (WEBrick is no longer in the
    # standard library). One request per connection; every response closes.
    #
    # Routes, by path:
    # - any request carrying Cache-Control: only-if-cached is answered 504,
    #   standing in for a shared cache in front of the origin that holds
    #   nothing for it (RFC 9111 §5.2.1.7);
    # - /echo/... answers 201 with X-Conformance-Reply and "echo-body";
    # - .../boards/4242(.json) answers 200 with ETag "v1", or a bare 304 when
    #   the request carries If-None-Match: "v1"; .../boards/4243(.json)
    #   likewise with ETag "v2", .../boards/4244(.json) with ETag "v3", and
    #   .../boards/4245(.json) with ETag "v4", or "v5" and another body once
    #   the representation has changed;
    # - .../status/NNN answers NNN (429 with Retry-After: 1);
    # - .../count/... answers 503;
    # - /upload/... answers 200 once the whole body has arrived;
    # - .../hold answers 200 only when released (or after 10 seconds), and
    #   records each held request closed if the client ends it while held;
    # - anything else answers 200 with "[]".
    # @api private
    class LoopbackServer
      HOLD_LIMIT = 10

      def initialize
        @server = TCPServer.new("127.0.0.1", 0)
        @requests = []
        @mutex = Mutex.new
        @released = false
        @changed = false
        @closed = []
        @threads = []
        @acceptor = Thread.new { accept_loop }
      end

      def base_url
        "http://127.0.0.1:#{@server.addr[1]}"
      end

      # The requests whose path ends with suffix.
      def requests_for(suffix)
        @mutex.synchronize { @requests.select { |r| r[:target].split("?", 2).first.end_with?(suffix) } }
      end

      # How many held requests whose path ends with suffix arrived, less those
      # the client ended while the server still held their reply.
      def open_holds(suffix)
        @mutex.synchronize do
          @requests.count { |r| held?(r) && r[:target].split("?", 2).first.end_with?(suffix) } -
            @closed.count { |path| path.end_with?(suffix) }
        end
      end

      # Changes .../boards/4245's representation: its body and its ETag.
      def change_representation
        @mutex.synchronize { @changed = true }
      end

      # Releases every held reply, now and from here on.
      def release_held
        @mutex.synchronize { @released = true }
      end

      def stop
        @server.close
        @acceptor.join(1)
        @threads.each { |thread| thread.join(1) }
      rescue IOError
        nil
      end

      private

      def accept_loop
        loop do
          socket = @server.accept
          @threads << Thread.new(socket) { |s| serve(s) }
        end
      rescue IOError, Errno::EBADF
        nil
      end

      def serve(socket)
        request = read_request(socket)
        if request
          @mutex.synchronize { @requests << request }
          hold(socket, request[:target].split("?", 2).first) if held?(request)
          status, headers, body = answer(request)
          # What the server answered, recorded before the client can see it.
          @mutex.synchronize { request[:status] = status }
          write_response(socket, status, headers, body)
        end
      rescue IOError, SystemCallError
        nil
      ensure
        socket.close unless socket.closed?
      end

      def read_request(socket)
        line = socket.gets("\r\n")
        line && read_request_after(socket, line)
      end

      def read_request_after(socket, line)
        method, target, = line.split(" ", 3)
        headers = {}
        lines = []
        while (header = socket.gets("\r\n")) && header != "\r\n"
          name, value = header.chomp("\r\n").split(":", 2)
          name = name.strip.downcase
          lines << [ name, value.to_s.strip ]
          # Repeated lines combine with commas (RFC 9110 §5.3), so a directive
          # on any Cache-Control line counts.
          headers[name] = [ headers[name], value.to_s.strip ].compact.join(", ")
        end
        socket.write("HTTP/1.1 100 Continue\r\n\r\n") if headers["expect"]&.casecmp?("100-continue")
        { method: method, target: target, headers: headers, header_lines: lines, body: read_body(socket, headers) }
      end

      def read_body(socket, headers)
        if headers["transfer-encoding"]&.downcase&.include?("chunked")
          body = "".b
          loop do
            size = socket.gets("\r\n").to_s.split(";").first.to_i(16)
            if size.zero?
              socket.gets("\r\n")
              break
            end
            body << socket.read(size)
            socket.read(2)
          end
          body
        elsif headers["content-length"]
          socket.read(headers["content-length"].to_i).to_s.b
        else
          "".b
        end
      end

      # Whether the request is one the server holds its reply back for: the
      # hold watches the socket, so it runs here rather than in answer, which
      # a subclass may override.
      def held?(request)
        request[:target].split("?", 2).first.end_with?("/hold") &&
          !Http.only_if_cached?(request[:headers]["cache-control"])
      end

      def answer(request)
        path = request[:target].split("?", 2).first
        if Http.only_if_cached?(request[:headers]["cache-control"])
          [ 504, {}, "" ]
        elsif path.start_with?("/echo/")
          [ 201, { "X-Conformance-Reply" => "reply-value", "Content-Type" => "text/plain" }, "echo-body" ]
        elsif path.match?(%r{/boards/#{REVALIDATED_ID}(\.json)?\z})
          revalidated(request[:headers]["if-none-match"], %("v1"), %({"id":"#{REVALIDATED_ID}","name":"Revalidated"}))
        elsif path.match?(%r{/boards/#{PROBED_ID}(\.json)?\z})
          revalidated(request[:headers]["if-none-match"], %("v2"), PROBED_BODY)
        elsif path.match?(%r{/boards/#{CACHE_ONLY_PROBED_ID}(\.json)?\z})
          revalidated(request[:headers]["if-none-match"], %("v3"), CACHE_ONLY_PROBED_BODY)
        elsif path.match?(%r{/boards/#{CHANGED_PROBED_ID}(\.json)?\z})
          etag = @mutex.synchronize { @changed } ? %("v5") : %("v4")
          revalidated(request[:headers]["if-none-match"], etag, CHANGED_PROBED_BODIES.fetch(etag))
        elsif (status = path[%r{/status/(\d{3})\z}, 1])
          status_response(status.to_i)
        elsif path.include?("/count/")
          [ 503, { "Content-Type" => "application/json" }, '{"error":"unavailable"}' ]
        elsif path.start_with?("/upload/")
          [ 200, { "Content-Type" => "application/json" }, %({"size":#{request[:body].bytesize}}) ]
        elsif path.end_with?("/hold")
          [ 200, { "Content-Type" => "application/json" }, "{}" ]
        else
          [ 200, { "Content-Type" => "application/json" }, "[]" ]
        end
      end

      # Holds the reply until released or HOLD_LIMIT, watching the socket: the
      # client ending the exchange shows as end of stream (or a reset) on a
      # connection that sends nothing more after its request.
      def hold(socket, path)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + HOLD_LIMIT
        until Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          break if @mutex.synchronize { @released }

          if peer_closed?(socket)
            @mutex.synchronize { @closed << path }
            break
          end
          sleep 0.02
        end
      end

      def peer_closed?(socket)
        socket.read_nonblock(1, exception: false).nil?
      rescue Errno::ECONNRESET
        true
      end

      def revalidated(validator, etag, body)
        if validator == etag
          [ 304, { "ETag" => etag }, "" ]
        else
          [ 200, { "Content-Type" => "application/json", "ETag" => etag }, body ]
        end
      end

      def status_response(status)
        headers = { "Content-Type" => "application/json" }
        headers["Retry-After"] = "1" if status == 429
        body = status == 304 ? "" : %({"error":"status #{status}"})
        headers.delete("Content-Type") if status == 304
        [ status, headers, body ]
      end

      def write_response(socket, status, headers, body)
        head = +"HTTP/1.1 #{status} Status\r\n"
        headers.each { |name, value| head << "#{name}: #{value}\r\n" }
        head << "Content-Length: #{body.bytesize}\r\n" unless status == 304
        head << "Connection: close\r\n\r\n"
        socket.write(head)
        socket.write(body) unless status == 304
      end
    end
  end
end
