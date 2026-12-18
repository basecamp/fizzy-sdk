# frozen_string_literal: true

module Fizzy
  # Signs in without a password. Fizzy emails a code to an address and, once the person types
  # it back, hands out a session token for {CookieAuth}.
  #
  # The two steps are one exchange as far as Fizzy is concerned: creating the session sets a
  # +pending_authentication_token+ cookie naming the address the code went to, and redeeming
  # the code has to send that cookie back or the code is refused. The flow keeps the token
  # between the calls, and hands it out for a caller that finishes in another process (a CLI
  # that prompts for the code on its next run), which picks it up again with +pending_token:+.
  #
  # Both requests go through the generated {Services::SessionsService}, so their paths and
  # bodies are the model's: +POST /session.json+ with +email_address+, then
  # +POST /session/magic_link.json+ with +code+.
  #
  # @example
  #   flow = Fizzy::MagicLinkFlow.new
  #   flow.create_session(email_address: "jane@example.com")
  #   # ... the person reads the code out of their email ...
  #   session = flow.redeem(code: "ABC123")
  #   client = Fizzy.client(auth: Fizzy::CookieAuth.new(session["session_token"]))
  #
  # @example Through an app executor
  #   # A sign-in is pre-authentication bootstrap: it must not carry the app's
  #   # own credential. Every ExecutorRequest the flow builds is marked
  #   # skip_auth, and carries the flow's own cookie as its only credential:
  #   # RedeemMagicLink's carries Cookie: pending_authentication_token=<the
  #   # pending token> (the flow's state, which the executor cannot know);
  #   # CreateSession's carries none. A DefaultExecutor the app wraps runs no
  #   # auth strategy for these; an executor doing its own auth should add none.
  #   flow = Fizzy::MagicLinkFlow.new(executor: my_executor)
  #
  # @example Signing in to a development Fizzy on the LAN, over plain http
  #   # Only behind the app's own development flag; the listed hosts are exempt
  #   # from HTTPS, never from the same-origin checks (see Config#initialize).
  #   flow = Fizzy::MagicLinkFlow.new(base_url: "http://fizzy.10.0.1.1.nip.io:3006",
  #     development_http_hosts: [ "fizzy.10.0.1.1.nip.io" ])
  #
  # @example Finishing in another process
  #   pending = Fizzy::MagicLinkFlow.new.tap { _1.create_session(email_address: email) }.pending_token
  #   # ... later ...
  #   Fizzy::MagicLinkFlow.new(pending_token: pending).redeem(code: code)
  class MagicLinkFlow
    # The cookie a pending sign-in is carried in between creating the session and redeeming
    # the code.
    PENDING_COOKIE = "pending_authentication_token"

    # The token a pending sign-in is waiting on, for a caller that finishes the flow in
    # another process.
    # @return [String, nil]

    # @param base_url [String] Fizzy API base URL
    # @param hooks [Hooks, nil] observability hooks
    # @param pending_token [String, nil] the pending token of a sign-in another flow started
    # @param faraday [#call, nil] the app's transport seam, as {Client#initialize} takes it
    # @param executor [#call, nil] the app's request executor, as {Client#initialize} takes
    #   it; the flow marks each request it hands it skip_auth and sets the pending cookie in
    #   it (see the example above)
    # @param development_http_hosts [Enumerable<String>, nil] hosts the sign-in may reach over
    #   plain http, as {Config#initialize} takes them: a self-hosted or LAN Fizzy a CLI signs in
    #   to. Set it only in development. An HTTPS exemption only, never an origin one
    # @raise [UsageError] when executor does not respond to #call, or is given with faraday:,
    #   or when base_url is plain http off localhost and the listed hosts
    def initialize(base_url: Config::DEFAULT_BASE_URL, hooks: nil, pending_token: nil, faraday: nil, executor: nil,
      development_http_hosts: nil)
      # Checked here, before FlowCookieExecutor wraps it: the wrapper is
      # callable whatever it wraps, so Client could not tell.
      Executor.check!(executor, faraday: faraday) if executor
      @pending_token = pending_token
      @lock = Mutex.new
      @config = Config.new(base_url: base_url, development_http_hosts: development_http_hosts)
      @hooks = hooks
      @faraday = faraday
      @executor = executor
      @client = client_with(PendingCookieAuth.new(nil))
    end

    # The flow as its pending token alone, [REDACTED] when one is held, as Go's
    # renders it: the rest is a client, a lock and the app's hooks. Read without
    # the lock, so a debugger stopped inside the flow can still render it.
    def inspect
      "#<#{self.class.name} pending=#{Security.redacted_inspect(@pending_token)}>"
    end

    def pretty_print(pp)
      pp.text(inspect)
    end

    # The pending authentication token of the sign-in under way, or nil before one starts.
    # @return [String, nil]
    def pending_token
      @lock.synchronize { @pending_token }
    end

    # Asks Fizzy to email a sign-in code to the address, and keeps the pending token the
    # answer carries for {#redeem}.
    #
    # @param email_address [String] the address to send the code to
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [String] the pending authentication token
    # @raise [APIError] when Fizzy answers without a pending token
    def create_session(email_address:, request_options: nil)
      answer = @client.sessions.create(email_address: email_address, request_options: request_options)
      token = answer.is_a?(Hash) ? answer["pending_authentication_token"] : nil
      raise APIError.new("Fizzy answered no pending authentication token") \
        unless token.is_a?(String) && !token.empty?

      @lock.synchronize { @pending_token = token }
    end

    # Redeems the code from the email, sending back the pending token as the cookie Fizzy
    # reads it from.
    #
    # @param code [String] the code from the magic-link email
    # @param request_options [RequestOptions, nil] per-call options carried to the transport
    # @return [Hash] +session_token+ and +requires_signup_completion+
    # @raise [UsageError] when no sign-in is pending
    # @raise [AuthError] when Fizzy refuses the code or the pending token
    def redeem(code:, request_options: nil)
      pending = pending_token
      raise UsageError.new("no sign-in is pending; call create_session first, or pass pending_token:") \
        if pending.nil? || pending.empty?

      # The cookie is bound to the token read here, so a sign-in that starts while this one is
      # under way (a hook can yield before the request is signed) cannot pair this code with
      # another's pending token.
      answer = client_with(PendingCookieAuth.new(pending)).sessions.redeem_magic_link(code: code, request_options: request_options)
      raise APIError.new("Fizzy answered no session token") \
        unless answer.is_a?(Hash) && answer["session_token"].is_a?(String)

      # The sign-in redeemed is consumed; one a create_session started meanwhile is not.
      @lock.synchronize { @pending_token = nil if @pending_token.equal?(pending) }
      answer.slice("session_token", "requires_signup_completion")
    end

    # A +Cookie+ header value carrying one cookie, its value percent-encoded as Rack decodes it.
    # @api private
    def self.cookie(name, value)
      encoded = value.to_s.b.gsub(/[^A-Za-z0-9\-_.~]/n) { |byte| format("%%%02X", byte.ord) }
      "#{name}=#{encoded}"
    end

    private

    # On the SDK's own stack, auth_strategy sends the step's cookie and nothing else; under an
    # app executor, the executor is handed each request marked skip_auth, with that cookie (or
    # none) in its headers instead.
    def client_with(auth_strategy)
      executor = @executor && FlowCookieExecutor.new(@executor, auth_strategy.cookie)
      Client.new(config: @config, auth_strategy: auth_strategy, hooks: @hooks, faraday: @faraday, executor: executor)
    end

    # Hands the app's executor each request marked +skip_auth+ (send without the client's
    # auth strategy), with the flow's cookie, when the step has one, as its only +Cookie+
    # header. A caller Cookie is refused before any request, so none is replaced.
    # @api private
    class FlowCookieExecutor
      def initialize(app, cookie)
        @app = app
        @cookie = cookie
      end

      def call(request)
        headers = request.headers.reject { |name, _| name.to_s.casecmp?("cookie") }
        headers = headers.merge("Cookie" => @cookie) if @cookie
        @app.call(request.with(headers: headers.freeze, skip_auth: true))
      end

      def supports_upload_progress?
        Executor.supports_upload_progress?(@app)
      end

      # The cookie as [REDACTED], the app's executor by its class.
      def inspect
        "#<#{self.class.name} app=#<#{@app.class.name}>, cookie=#{Security.redacted_inspect(@cookie)}>"
      end

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # Sends one pending token, when given one, as the cookie Fizzy reads the pending sign-in
    # from, and no other credentials: there are none yet.
    # @api private
    class PendingCookieAuth
      include AuthStrategy

      def initialize(token)
        @token = token
      end

      def authenticate(headers)
        headers["Cookie"] = cookie if cookie
      end

      # The +Cookie+ header value carrying the pending token, or nil when there is none.
      def cookie
        MagicLinkFlow.cookie(PENDING_COOKIE, @token) unless @token.nil? || @token.empty?
      end

      # The token as [REDACTED].
      def inspect
        "#<#{self.class.name} token=#{Security.redacted_inspect(@token)}>"
      end

      def pretty_print(pp)
        pp.text(inspect)
      end
    end
  end
end
