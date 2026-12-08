# frozen_string_literal: true

module Fizzy
  # The request executor seam (basecamp-sdk SPEC §13 "Request Executor").
  #
  # An executor is any object responding to +call(request)+, taking a
  # {ExecutorRequest} and returning an {ExecutorResponse} whatever its status.
  # Give one to {Client#initialize} as +executor:+ and every API request goes
  # through it: the SDK then neither authenticates, retries nor follows
  # redirects. The SDK still builds the request, validates the caller's
  # headers, maps the response's status to an error, decodes it, follows a
  # walk's next links (one execute per page) and fires the request hooks once
  # per execute, with attempt 1.
  #
  # {DefaultExecutor} is today's stack as an executor an app can wrap.
  #
  # Typed outcomes an executor raises:
  # - {Executor::CacheMiss}: an only-if-cached request it cannot answer
  #   (becomes {CacheMissError}, +cache_miss+, not retryable);
  # - {Executor::Timeout}: it gave up waiting (becomes {NetworkError},
  #   retryable: the caller's to decide; the SDK never resends). Ruby's own
  #   ::Timeout::Error, Net::OpenTimeout and Net::ReadTimeout among its kinds,
  #   is read the same way;
  # - a {Fizzy::Error} (a wrapped {DefaultExecutor}'s verdict) passes through
  #   unchanged;
  # - any other StandardError is the app's own and reaches the caller, and
  #   +on_request_end+'s result, unchanged: the same instance, not wrapped as
  #   a {NetworkError}, copied or re-rendered. A caller that wants one error
  #   type rescues {Fizzy::Error} and its executor's errors; the SDK's own
  #   failures (statuses, decoding, usage refusals) are still {Fizzy::Error}.
  # Cancellation is Ruby's own: +Timeout.timeout+ around the call, or
  # +Thread#raise+/+Thread#kill+ with an exception that is not a
  # StandardError. The SDK rescues StandardError only, so it propagates
  # unwrapped.
  #
  # @example An executor that sends through the app's own runtime
  #   executor = lambda do |request|
  #     reply = MyRuntime.send(request.method, request.url, headers: request.headers,
  #       body: request.body&.read_all, retry: request.idempotent)
  #     Fizzy::ExecutorResponse.new(status: reply.code, headers: reply.headers, body: reply.body)
  #   end
  #   client = Fizzy::Client.new(config: config, executor: executor)
  #
  # Say when a response was revalidated (basecamp-sdk SPEC §13 "Revalidated
  # responses"). If the executor's cache sent its validators and the origin
  # answered *this* request 304, return the stored 200 with
  # +not_modified: true+. The SDK can't see that for itself: on a GET answered
  # 2xx the request hooks report it as +from_cache+ on +on_request_end+, and
  # anything else ignores it (a 304 handed back is still +api_error+). Left
  # false, the hooks report +from_cache+ false; set wrongly, it hides a
  # change, so never set it for a response the cache served without asking
  # the origin. {DefaultExecutor} keeps no store, so it never sets it.
  #
  # Upload progress is a declared capability. An executor that calls a
  # {RequestBody#on_progress} as bytes go out says so by answering
  # +supports_upload_progress?+ with true; one that does not define it is
  # taken not to report. The SDK never depends on progress firing: a caller
  # showing progress checks {Client#supports_upload_progress?}.
  module Executor
    # Refuses what cannot be a client's executor, at construction: an object
    # that does not respond to +call+, or one given beside +faraday:+, which
    # belongs to the default stack. {Client} and {MagicLinkFlow} both check
    # here, before anything wraps the executor.
    # @raise [UsageError]
    def self.check!(executor, faraday:)
      raise UsageError.new("executor must respond to #call") unless executor.respond_to?(:call)
      raise UsageError.new("executor: and faraday: cannot be combined", \
        hint: "faraday: configures the default executor's transport, which a client with an app executor never " \
              "uses; install it on a Fizzy::DefaultExecutor instead, or drop it.") if faraday
    end

    # Whether an executor declares that it reports upload progress.
    # @param executor [#call]
    # @return [Boolean]
    def self.supports_upload_progress?(executor)
      executor.respond_to?(:supports_upload_progress?) && executor.supports_upload_progress? == true
    end

    # Raise from an executor when a cache-only request (Cache-Control:
    # only-if-cached) finds nothing stored.
    class CacheMiss < StandardError
      def initialize(message = "cache-only request found nothing stored")
        super
      end
    end

    # Raise from an executor when it gave up waiting for an answer.
    class Timeout < StandardError
      def initialize(message = "executor timed out")
        super
      end
    end
  end
end
