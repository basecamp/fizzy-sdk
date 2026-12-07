package fizzy

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// fizzySessions answers the two halves of a magic-link sign-in as Fizzy does: 201 with
// the pending token for {email_address} at /session.json, and the session for {code} at
// /session/magic_link.json only when the pending token comes back as the cookie.
func fizzySessions(t *testing.T, pending string) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var params map[string]any
		_ = json.Unmarshal(body, &params)
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/session.json":
			if params["email_address"] != "jane@example.com" || len(params) != 1 {
				t.Errorf("create session body = %s, want only email_address", body)
			}
			w.WriteHeader(http.StatusCreated)
			_, _ = io.WriteString(w, `{"pending_authentication_token":"`+pending+`"}`)
		case r.Method == http.MethodPost && r.URL.Path == "/session/magic_link.json":
			if params["code"] != "ABC123" || len(params) != 1 {
				t.Errorf("redeem body = %s, want only code", body)
			}
			cookie, err := r.Cookie(PendingAuthenticationCookie)
			if err != nil || cookie.Value == "" {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = io.WriteString(w, `{"message":"Enter your email address to sign in."}`)
				return
			}
			if r.Header.Get("Authorization") != "" {
				t.Errorf("redeem sent an Authorization header")
			}
			w.Header().Set("X-Pending-Seen", cookie.Value)
			_, _ = io.WriteString(w, `{"session_token":"st-1","requires_signup_completion":false}`)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

func TestMagicLinkFlowSignsInThroughFizzysSessionRoutes(t *testing.T) {
	server := fizzySessions(t, "pend-1")
	flow := NewMagicLinkFlow(server.URL, nil)

	pending, err := flow.CreateSession(context.Background(), "jane@example.com")
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if pending.PendingAuthenticationToken != "pend-1" || flow.PendingToken() != "pend-1" {
		t.Fatalf("pending = %+v, flow keeps %q; want pend-1", pending, flow.PendingToken())
	}

	session, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if err != nil {
		t.Fatalf("RedeemMagicLink: %v", err)
	}
	if session.SessionToken != "st-1" || session.RequiresSignupCompletion {
		t.Errorf("session = %+v, want st-1 with no signup to complete", session)
	}
	if flow.PendingToken() != "" {
		t.Errorf("the pending token outlived its redeem")
	}
}

// A token Fizzy hands out can carry characters a cookie cannot; it goes out escaped, as
// Rack unescapes it.
func TestMagicLinkFlowEscapesThePendingCookie(t *testing.T) {
	var seen string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = r.Header.Get("Cookie")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"session_token":"st-1","requires_signup_completion":true}`)
	}))
	t.Cleanup(server.Close)

	flow := ResumeMagicLinkFlow(server.URL, nil, "eyJ a/b+c==--d")
	session, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if err != nil {
		t.Fatalf("RedeemMagicLink: %v", err)
	}
	if want := "pending_authentication_token=eyJ%20a%2Fb%2Bc%3D%3D--d"; seen != want {
		t.Errorf("Cookie = %q, want %q", seen, want)
	}
	if !session.RequiresSignupCompletion {
		t.Errorf("requires_signup_completion was lost")
	}
}

func TestMagicLinkFlowResumesWithAPendingTokenFromAnotherProcess(t *testing.T) {
	server := fizzySessions(t, "unused")
	flow := ResumeMagicLinkFlow(server.URL, nil, "pend-9")

	session, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if err != nil {
		t.Fatalf("RedeemMagicLink: %v", err)
	}
	if session.SessionToken != "st-1" {
		t.Errorf("session = %+v", session)
	}
}

func TestMagicLinkFlowRefusesARedeemWithNothingPending(t *testing.T) {
	server := fizzySessions(t, "unused")
	flow := NewMagicLinkFlow(server.URL, nil)

	_, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if e := AsError(err); e == nil || e.Code != CodeUsage {
		t.Fatalf("err = %v, want a usage error", err)
	}
}

// Fizzy answers 401 for a wrong code or a missing cookie, and that is an auth error, not
// a retry.
func TestMagicLinkFlowReportsARefusedCodeAsAnAuthError(t *testing.T) {
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, `{"message":"Try another code."}`)
	}))
	t.Cleanup(server.Close)
	flow := ResumeMagicLinkFlow(server.URL, nil, "pend-1")

	_, err := flow.RedeemMagicLink(context.Background(), "WRONG1")
	if e := AsError(err); e == nil || e.Code != CodeAuth || e.HTTPStatus != http.StatusUnauthorized {
		t.Fatalf("err = %v, want an auth error", err)
	}
	if requests != 1 {
		t.Errorf("requests = %d, want 1", requests)
	}
	if flow.PendingToken() != "pend-1" {
		t.Errorf("a refused code dropped the pending token; the person can still try again")
	}
}

func TestMagicLinkFlowLoginSavesTheSessionToken(t *testing.T) {
	t.Setenv("FIZZY_NO_KEYRING", "1")
	server := fizzySessions(t, "pend-1")
	flow := ResumeMagicLinkFlow(server.URL, nil, "pend-1")
	store := NewCredentialStore(t.TempDir())
	manager := NewAuthManagerWithStore(&Config{BaseURL: server.URL}, store)

	session, err := flow.Login(context.Background(), manager, "ABC123")
	if err != nil {
		t.Fatalf("Login: %v", err)
	}
	if session.SessionToken != "st-1" {
		t.Errorf("session = %+v", session)
	}
}

// recordingFlowExecutor answers the magic-link steps in order and keeps each
// request it was handed.
type recordingFlowExecutor struct {
	requests []*ExecutorRequest
}

func (e *recordingFlowExecutor) Execute(_ context.Context, req *ExecutorRequest) (*http.Response, error) {
	e.requests = append(e.requests, req)
	status, body := http.StatusCreated, `{"pending_authentication_token":"pend 1/é"}`
	if req.OperationID == "RedeemMagicLink" {
		status, body = http.StatusOK, `{"session_token":"st-1","requires_signup_completion":false}`
	}
	return &http.Response{
		StatusCode: status,
		Header:     http.Header{"Content-Type": []string{"application/json"}},
		Body:       io.NopCloser(strings.NewReader(body)),
	}, nil
}

func TestMagicLinkFlowUnderAnExecutorSendsThePendingCookieOnRedeem(t *testing.T) {
	executor := &recordingFlowExecutor{}
	flow := NewMagicLinkFlow("https://fizzy.example", nil, WithMagicLinkExecutor(executor))

	if _, err := flow.CreateSession(context.Background(), "jane@example.com"); err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	session, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if err != nil {
		t.Fatalf("RedeemMagicLink: %v", err)
	}
	if session.SessionToken != "st-1" {
		t.Errorf("session token = %q, want st-1", session.SessionToken)
	}

	if len(executor.requests) != 2 {
		t.Fatalf("executor saw %d requests, want 2", len(executor.requests))
	}
	create, redeem := executor.requests[0], executor.requests[1]
	if create.OperationID != "CreateSession" || redeem.OperationID != "RedeemMagicLink" {
		t.Fatalf("operations = %q, %q", create.OperationID, redeem.OperationID)
	}
	for _, name := range []string{"Cookie", "Authorization"} {
		if v := create.Header.Values(name); len(v) != 0 {
			t.Errorf("CreateSession carried %s %q, want none", name, v)
		}
	}
	if got, want := redeem.Header.Values("Cookie"), []string{"pending_authentication_token=pend%201%2F%C3%A9"}; len(got) != 1 || got[0] != want[0] {
		t.Errorf("RedeemMagicLink Cookie = %q, want %q", got, want)
	}
	if v := redeem.Header.Values("Authorization"); len(v) != 0 {
		t.Errorf("RedeemMagicLink carried Authorization %q", v)
	}
	if flow.PendingToken() != "" {
		t.Errorf("pending token %q left after a redeem", flow.PendingToken())
	}
}

func TestMagicLinkFlowResumedUnderAnExecutorSendsTheResumedCookie(t *testing.T) {
	executor := &recordingFlowExecutor{}
	flow := ResumeMagicLinkFlow("https://fizzy.example", nil, "resumed", WithMagicLinkExecutor(executor))

	if _, err := flow.RedeemMagicLink(context.Background(), "ABC123"); err != nil {
		t.Fatalf("RedeemMagicLink: %v", err)
	}
	if len(executor.requests) != 1 || executor.requests[0].Header.Get("Cookie") != "pending_authentication_token=resumed" {
		t.Fatalf("requests = %+v, want one redeem with the resumed cookie", executor.requests)
	}
}

func TestMagicLinkFlowUnderAnExecutorRefusesACallerCookie(t *testing.T) {
	executor := &recordingFlowExecutor{}
	flow := ResumeMagicLinkFlow("https://fizzy.example", nil, "resumed", WithMagicLinkExecutor(executor))
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Cookie": []string{"session_token=theirs"}}})

	_, err := flow.RedeemMagicLink(ctx, "ABC123")
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
		t.Fatalf("err = %v, want a usage error", err)
	}
	if len(executor.requests) != 0 {
		t.Errorf("executor was called %d times, want 0", len(executor.requests))
	}
	if flow.PendingToken() != "resumed" {
		t.Errorf("a refused redeem consumed the pending token")
	}
}

func TestMagicLinkFlowRefusesATransportBesideAnExecutor(t *testing.T) {
	defer func() {
		if recover() == nil {
			t.Fatal("NewMagicLinkFlow accepted an httpClient Transport beside an executor")
		}
	}()
	NewMagicLinkFlow("https://fizzy.example", &http.Client{Transport: http.DefaultTransport}, WithMagicLinkExecutor(&recordingFlowExecutor{}))
}

type progressFlowExecutor struct{ recordingFlowExecutor }

func (*progressFlowExecutor) SupportsUploadProgress() bool { return true }

func TestMagicLinkFlowCookieExecutorKeepsTheAppsUploadProgress(t *testing.T) {
	if !ExecutorSupportsUploadProgress(flowCookieExecutor{app: &progressFlowExecutor{}}) {
		t.Error("the flow's cookie executor hid the app executor's upload progress")
	}
	if ExecutorSupportsUploadProgress(flowCookieExecutor{app: &recordingFlowExecutor{}}) {
		t.Error("the flow's cookie executor declared upload progress its app executor does not")
	}
}
