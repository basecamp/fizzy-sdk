# frozen_string_literal: true

module Fizzy
  # The retry policy an {ExecutorRequest} carries: what the default executor
  # would do with it, for an app executor that wants to honour it exactly.
  # Read-only; the SDK never retries under an app executor and does not check
  # what the executor did with it. A Retry-After on a retried 429 or 503
  # replaces the computed delay; one past Http::MAX_RETRY_AFTER_SECONDS ends
  # the retries.
  #
  # - +max_attempts+: total attempts, the first included; 1 when the default
  #   stack would not retry the request. Fizzy's default stack retries every
  #   method but POST, unless the operation says otherwise (a DELETE marked
  #   not retryable, a POST marked retryable), up to +Config#max_retries+.
  # - +retry_on+: the statuses retried (frozen Array of Integer): 429 and
  #   every 5xx, as the default stack's error taxonomy has it.
  # - +base_delay_ms+: the first retry's delay before jitter.
  # - +backoff+: "exponential", as the default stack backs off.
  RetryPolicy = Data.define(:max_attempts, :retry_on, :base_delay_ms, :backoff) do
    # The policy the default stack applies to a request.
    # @api private
    # @param retried [Boolean] whether the default stack retries the request
    # @return [RetryPolicy]
    def self.for(retried:, cap: Config::DEFAULT_MAX_RETRIES, base_delay: Config::DEFAULT_BASE_DELAY)
      new(max_attempts: retried ? [ cap, 1 ].max : 1, retry_on: [ 429, *500..599 ],
        base_delay_ms: (base_delay * 1000).to_i, backoff: "exponential")
    end

    # One attempt, nothing retried.
    # @return [RetryPolicy]
    def self.once
      new(max_attempts: 1, retry_on: [], base_delay_ms: 0, backoff: "constant")
    end

    def initialize(max_attempts:, retry_on:, base_delay_ms:, backoff:)
      super(max_attempts: max_attempts, retry_on: retry_on.dup.freeze, base_delay_ms: base_delay_ms, backoff: backoff)
    end

    # Whether a response with this status is retried, attempts permitting.
    # @param status [Integer]
    # @return [Boolean]
    def retries?(status)
      max_attempts > 1 && retry_on.include?(status)
    end
  end
end
