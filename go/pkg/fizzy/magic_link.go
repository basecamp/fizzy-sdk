package fizzy

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"sync"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// PendingAuthenticationCookie is the cookie a pending sign-in is carried in between
// creating the session and redeeming the code.
const PendingAuthenticationCookie = "pending_authentication_token"

// MagicLinkFlow signs in without a password. Fizzy emails a code to an address and,
// once the person types it back, answers a session token for CookieAuth.
//
// The two steps are one exchange as far as Fizzy is concerned: CreateSession answers a
// pending authentication token, and RedeemMagicLink has to send it back as the
// pending_authentication_token cookie or the code is refused. The flow keeps the token
// between the calls, and hands it out (PendingToken) for a caller that finishes in
// another process — a CLI that prompts for the code on its next run — which picks it
// back up with ResumeMagicLinkFlow.
//
// Both steps go out through the generated SessionsService routes (/session.json and
// /session/magic_link.json) and their generated request and response types.
type MagicLinkFlow struct {
	client *Client
	// redeemClient builds the client a redeem goes out on, the pending cookie
	// bound to it; nil sends the redeem on client, whose auth strategy adds the
	// cookie.
	redeemClient func(cookie string) *Client

	mu      sync.Mutex
	pending string
}

// MagicLinkOption configures a MagicLinkFlow.
type MagicLinkOption func(*magicLinkConfig)

type magicLinkConfig struct {
	executor Executor
	devHosts []string
}

// WithMagicLinkDevelopmentHTTPHosts lets the flow's base URL use plain http on
// these exact hosts, as WithDevelopmentHTTPHosts does a Client's: for a CLI
// signing in to a Fizzy on the LAN or a self-hosted development box, e.g.
// http://fizzy.10.0.1.1.nip.io:3006. Same rules: bare hosts, exact and
// case-insensitive match with any port, an HTTPS exemption only and never an
// origin one, set only in development builds. A malformed entry panics with a
// usage *Error.
func WithMagicLinkDevelopmentHTTPHosts(hosts ...string) MagicLinkOption {
	return func(c *magicLinkConfig) {
		c.devHosts = append(c.devHosts, hosts...)
	}
}

// WithMagicLinkExecutor sends the flow's requests through e, as WithExecutor does
// a Client's. The SDK authenticates nothing under an app executor, and a caller
// Cookie is refused, so the flow hands e the pending token itself: RedeemMagicLink's
// ExecutorRequest carries Cookie: pending_authentication_token=<token>. It is the
// flow's state, which e cannot know; CreateSession carries no Cookie. Signing in
// comes before any session, so every request the flow builds is marked SkipAuth:
// e sends it without the app's credentials, and a DefaultExecutor e delegates to
// runs no auth strategy on it. An httpClient with a Transport given beside e is
// refused, as WithExecutor refuses WithTransport.
func WithMagicLinkExecutor(e Executor) MagicLinkOption {
	return func(c *magicLinkConfig) {
		c.executor = e
	}
}

// NewMagicLinkFlow creates a flow against baseURL. A non-nil httpClient lends its
// Transport and Timeout; the flow sends no credentials, since there are none yet. Like
// NewClient, it panics on a base URL that is not HTTPS (localhost, and the hosts
// WithMagicLinkDevelopmentHTTPHosts lists, aside).
func NewMagicLinkFlow(baseURL string, httpClient *http.Client, options ...MagicLinkOption) *MagicLinkFlow {
	var cfg magicLinkConfig
	for _, option := range options {
		option(&cfg)
	}
	var opts []ClientOption
	if httpClient != nil {
		if httpClient.Transport != nil {
			opts = append(opts, WithTransport(httpClient.Transport))
		}
		if httpClient.Timeout > 0 {
			opts = append(opts, WithTimeout(httpClient.Timeout))
		}
	}
	if len(cfg.devHosts) > 0 {
		opts = append(opts, WithDevelopmentHTTPHosts(cfg.devHosts...))
	}
	clientConfig := &Config{BaseURL: NormalizeBaseURL(baseURL)}
	if cfg.executor == nil {
		opts = append(opts, WithAuthStrategy(pendingCookieAuth{}))
		return &MagicLinkFlow{client: NewClient(clientConfig, nil, opts...)}
	}
	app := cfg.executor
	clientWith := func(e Executor) *Client {
		return NewClient(clientConfig, nil, append(opts[:len(opts):len(opts)], WithExecutor(e), withoutAmbientAuth())...)
	}
	return &MagicLinkFlow{
		client: clientWith(app),
		redeemClient: func(cookie string) *Client {
			return clientWith(flowCookieExecutor{app: app, cookie: cookie})
		},
	}
}

// ResumeMagicLinkFlow creates a flow that picks up where another left off, with the
// pending token that one handed out through PendingToken.
func ResumeMagicLinkFlow(baseURL string, httpClient *http.Client, pendingToken string, options ...MagicLinkOption) *MagicLinkFlow {
	flow := NewMagicLinkFlow(baseURL, httpClient, options...)
	flow.pending = pendingToken
	return flow
}

// CreateSession asks Fizzy to email a sign-in code to emailAddress, and keeps the
// pending token the answer carries for RedeemMagicLink.
func (f *MagicLinkFlow) CreateSession(ctx context.Context, emailAddress string) (*generated.PendingAuthentication, error) {
	pending, _, err := f.client.Sessions().Create(ctx, &generated.CreateSessionRequest{EmailAddress: emailAddress})
	if err != nil {
		return nil, err
	}
	f.mu.Lock()
	f.pending = pending.PendingAuthenticationToken
	f.mu.Unlock()
	return pending, nil
}

// PendingToken is the token a pending sign-in is waiting on, or "" when none is, for a
// caller that finishes the flow in another process.
func (f *MagicLinkFlow) PendingToken() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.pending
}

// RedeemMagicLink sends the code from the email back with the pending token, and
// answers the session Fizzy signed in. Without a pending token — no CreateSession
// before it, and none given to ResumeMagicLinkFlow — there is nothing to redeem against.
func (f *MagicLinkFlow) RedeemMagicLink(ctx context.Context, code string) (*generated.SessionAuthorization, error) {
	pending := f.PendingToken()
	if pending == "" {
		return nil, &Error{
			Code:    CodeUsage,
			Message: "no sign-in is pending",
			Hint:    "call CreateSession first, or resume with the pending token",
		}
	}
	client := f.client
	if f.redeemClient != nil {
		// The cookie is bound to the token read here, so a sign-in that starts while
		// this one is under way cannot pair this code with another's pending token.
		client = f.redeemClient(PendingAuthenticationCookie + "=" + escapeCookieValue(pending))
	} else {
		ctx = context.WithValue(ctx, pendingTokenKey{}, pending)
	}
	session, _, err := client.Sessions().RedeemMagicLink(ctx, &generated.RedeemMagicLinkRequest{Code: code})
	if err != nil {
		return nil, err
	}
	// The sign-in redeemed is consumed; one a CreateSession started meanwhile is not.
	f.mu.Lock()
	if f.pending == pending {
		f.pending = ""
	}
	f.mu.Unlock()
	return session, nil
}

// Login redeems the code and stores the session token Fizzy answers. When the answer
// says RequiresSignupCompletion, the caller completes the signup next
// (SessionsService.CompleteSignup) with that session.
func (f *MagicLinkFlow) Login(ctx context.Context, authManager *AuthManager, code string) (*generated.SessionAuthorization, error) {
	session, err := f.RedeemMagicLink(ctx, code)
	if err != nil {
		return nil, err
	}
	if err := authManager.SaveSessionToken(session.SessionToken); err != nil {
		return nil, fmt.Errorf("failed to save session token: %w", err)
	}
	return session, nil
}

type pendingTokenKey struct{}

// withoutAmbientAuth marks every request the client hands its executor
// SkipAuth: the flow's, which carry no credential but the flow's own cookie.
func withoutAmbientAuth() ClientOption {
	return func(c *Client) {
		c.skipAuth = true
	}
}

// pendingCookieAuth sends no credentials, except the pending token as the
// pending_authentication_token cookie on the redeem it is handed to.
type pendingCookieAuth struct{}

func (pendingCookieAuth) Authenticate(ctx context.Context, req *http.Request) error {
	if token, ok := ctx.Value(pendingTokenKey{}).(string); ok && token != "" {
		req.Header.Add("Cookie", PendingAuthenticationCookie+"="+escapeCookieValue(token))
	}
	return nil
}

// flowCookieExecutor hands the app's executor each request with the flow's cookie
// as its Cookie header. A caller Cookie is refused before any request, so none is
// replaced.
type flowCookieExecutor struct {
	app    Executor
	cookie string
}

func (e flowCookieExecutor) Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	withCookie := *req
	withCookie.Header = req.Header.Clone()
	if withCookie.Header == nil {
		withCookie.Header = http.Header{}
	}
	withCookie.Header.Set("Cookie", e.cookie)
	return e.app.Execute(ctx, &withCookie)
}

func (e flowCookieExecutor) SupportsUploadProgress() bool {
	return ExecutorSupportsUploadProgress(e.app)
}

// escapeCookieValue percent-encodes everything but ASCII letters, digits and -_.~, as
// Rack unescapes a cookie value; a raw token can carry characters a cookie cannot.
func escapeCookieValue(value string) string {
	return strings.ReplaceAll(url.QueryEscape(value), "+", "%20")
}
