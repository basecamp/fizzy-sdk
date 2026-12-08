package fizzy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// opEvent is one operation hook call.
type opEvent struct {
	kind string // "gate", "start", "end"
	op   OperationInfo
	err  error
}

type opCtxKey struct{}

// operationRecordingHooks records the operation hooks, and whether each
// request went out on the context OnOperationStart returned.
type operationRecordingHooks struct {
	mu      sync.Mutex
	events  []opEvent
	gateErr error
	onCtx   int // requests sent on the start hook's context
	reqs    int
}

func (h *operationRecordingHooks) OnOperationGate(ctx context.Context, op OperationInfo) (context.Context, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.events = append(h.events, opEvent{kind: "gate", op: op})
	return ctx, h.gateErr
}
func (h *operationRecordingHooks) OnOperationStart(ctx context.Context, op OperationInfo) context.Context {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.events = append(h.events, opEvent{kind: "start", op: op})
	return context.WithValue(ctx, opCtxKey{}, op.Operation)
}
func (h *operationRecordingHooks) OnOperationEnd(_ context.Context, op OperationInfo, err error, _ time.Duration) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.events = append(h.events, opEvent{kind: "end", op: op, err: err})
}
func (h *operationRecordingHooks) OnRequestStart(ctx context.Context, _ RequestInfo) context.Context {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.reqs++
	if ctx.Value(opCtxKey{}) != nil {
		h.onCtx++
	}
	return ctx
}
func (h *operationRecordingHooks) OnRequestEnd(context.Context, RequestInfo, RequestResult) {}
func (h *operationRecordingHooks) OnRetry(context.Context, RequestInfo, int, error)         {}

func (h *operationRecordingHooks) take() []opEvent {
	h.mu.Lock()
	defer h.mu.Unlock()
	events := h.events
	h.events = nil
	return events
}

// assertOnePair checks events are exactly gate, start, end for op, the end
// carrying wantErr (errors.Is), or nil.
func assertOnePair(t *testing.T, events []opEvent, service, operation string, mutation bool, wantErr error) {
	t.Helper()
	if len(events) != 3 || events[0].kind != "gate" || events[1].kind != "start" || events[2].kind != "end" {
		t.Fatalf("events %+v, want gate, start, end once each", events)
	}
	for _, e := range events {
		if e.op.Service != service || e.op.Operation != operation || e.op.IsMutation != mutation {
			t.Fatalf("%s hook saw %+v, want %s.%s mutation=%t", e.kind, e.op, service, operation, mutation)
		}
	}
	end := events[2].err
	if wantErr == nil && end != nil {
		t.Fatalf("OnOperationEnd error %v, want nil", end)
	}
	// The very error the call returned, not a copy of its text.
	if wantErr != nil && end != wantErr { //nolint:errorlint // identity is the point
		t.Fatalf("OnOperationEnd error %v (%T), want the call's own %v (%T)", end, end, wantErr, wantErr)
	}
}

func operationHooksClient(t *testing.T, baseURL string, h Hooks) *AccountClient {
	t.Helper()
	return NewClient(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "test"},
		WithHooks(h), WithMaxRetries(1), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)).
		ForAccount("999")
}

func TestOperationHooks_EveryGeneratedOperationFiresOnePair(t *testing.T) {
	ps := newPageServer(t,
		pageReply{body: "[" + boardJSON + "]"},
		pageReply{status: 201, body: boardJSON},
		pageReply{status: 404, body: `{"error":"not found"}`},
		pageReply{status: 404, body: `{"error":"not found"}`},
	)
	h := &operationRecordingHooks{}
	account := operationHooksClient(t, ps.URL, h)

	if _, _, err := account.Boards().List(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	assertOnePair(t, h.take(), "Boards", "List", false, nil)

	if _, _, err := account.Boards().Create(context.Background(), &generated.CreateBoardRequest{Name: "B"}); err != nil {
		t.Fatal(err)
	}
	assertOnePair(t, h.take(), "Boards", "Create", true, nil)

	_, _, err := account.Boards().Get(context.Background(), "1")
	if err == nil {
		t.Fatal("Get answered 404 succeeded")
	}
	assertOnePair(t, h.take(), "Boards", "Get", false, err)

	// A service on the Client rather than an account fires them too.
	_, _, err = account.parent.Identity().GetMyIdentity(context.Background())
	if err == nil {
		t.Fatal("GetMyIdentity answered 404 succeeded")
	}
	assertOnePair(t, h.take(), "Identity", "GetMyIdentity", false, err)

	if h.reqs != 4 || h.onCtx != 4 {
		t.Fatalf("%d of %d requests went out on the start hook's context, want 4 of 4", h.onCtx, h.reqs)
	}
}

func TestOperationHooks_PageReadsAreOneOperation(t *testing.T) {
	ps := newPageServer(t,
		pageReply{body: "[" + boardJSON + "]", headers: map[string]string{"Link": "</999/boards.json?page=2>; rel=\"next\""}},
		pageReply{body: "[" + boardJSON + "]"},
	)
	h := &operationRecordingHooks{}
	account := operationHooksClient(t, ps.URL, h)

	first, err := account.Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatal(err)
	}
	assertOnePair(t, h.take(), "Boards", "List", false, nil)

	if _, err := account.Boards().ListPage(context.Background(), "", first.Next); err != nil {
		t.Fatal(err)
	}
	// The continuation's path probe runs the list method too: still one pair.
	assertOnePair(t, h.take(), "Boards", "List", false, nil)

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err = account.Boards().ListPage(ctx, "", first.Next)
	if err == nil {
		t.Fatal("a cancelled continuation read succeeded")
	}
	assertOnePair(t, h.take(), "Boards", "List", false, err)

	// A refused continuation is refused inside the operation.
	_, err = account.Boards().ListPage(context.Background(), "", "https://elsewhere.example/999/boards.json")
	if err == nil {
		t.Fatal("an off-origin continuation was accepted")
	}
	assertOnePair(t, h.take(), "Boards", "List", false, err)

	if got := len(ps.recorded()); got != 2 {
		t.Fatalf("%d requests, want 2", got)
	}
}

func TestOperationHooks_GateRefusalSendsNothing(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	refusal := errors.New("refused by the gate")
	h := &operationRecordingHooks{gateErr: refusal}
	account := operationHooksClient(t, ps.URL, h)

	_, _, err := account.Boards().List(context.Background(), "")
	if !errors.Is(err, refusal) {
		t.Fatalf("error %v, want the gate's", err)
	}
	if events := h.take(); len(events) != 1 || events[0].kind != "gate" {
		t.Fatalf("events %+v, want the gate alone", events)
	}
	_, err = account.Boards().ListPage(context.Background(), "", "")
	if !errors.Is(err, refusal) {
		t.Fatalf("page read error %v, want the gate's", err)
	}
	// A context that already went through an operation of the same id (one an
	// executor or hook forwarded, or one kept after its call) is gated again.
	marked := context.WithValue(context.Background(), activeOperationKey{}, activeOperation{id: "ListBoards"})
	if _, _, err = account.Boards().List(marked, ""); !errors.Is(err, refusal) {
		t.Fatalf("a call on an operation's context: error %v, want the gate's", err)
	}
	if got := len(ps.recorded()); got != 0 {
		t.Fatalf("%d requests sent past a refusing gate", got)
	}
}

func TestOperationHooks_CacheMissDoesNotTripTheCircuit(t *testing.T) {
	if shouldTripCircuit(&Error{Code: CodeCacheMiss, HTTPStatus: http.StatusGatewayTimeout}) {
		t.Fatal("a cache-only miss (a 504) counts as a circuit failure")
	}
	// Wrapped, as the executor seam and the GET path return them.
	if shouldTripCircuit(fmt.Errorf("executor: %w", &Error{Code: CodeCacheMiss, HTTPStatus: http.StatusGatewayTimeout})) {
		t.Fatal("a wrapped cache-only miss counts as a circuit failure")
	}
	if shouldTripCircuit(fmt.Errorf("get: %w", &Error{Code: CodeRateLimit, HTTPStatus: http.StatusTooManyRequests})) {
		t.Fatal("a wrapped 429 counts as a circuit failure")
	}
	if !shouldTripCircuit(&Error{Code: CodeAPI, HTTPStatus: http.StatusGatewayTimeout}) {
		t.Fatal("a server's 504 no longer counts as a circuit failure")
	}
}

func TestOperationHooks_ResilienceGateIsLive(t *testing.T) {
	ps := newPageServer(t,
		pageReply{status: http.StatusInternalServerError},
		pageReply{status: http.StatusInternalServerError},
	)
	cfg := &ResilienceConfig{CircuitBreaker: &CircuitBreakerConfig{FailureThreshold: 1, OpenTimeout: time.Hour, SuccessThreshold: 1}}
	account := NewClient(&Config{BaseURL: ps.URL}, &StaticTokenProvider{Token: "test"},
		WithMaxRetries(1), WithResilience(cfg)).ForAccount("999")

	if _, _, err := account.Boards().List(context.Background(), ""); err == nil {
		t.Fatal("a 500 succeeded")
	}
	_, _, err := account.Boards().List(context.Background(), "")
	if !errors.Is(err, ErrCircuitOpen) {
		t.Fatalf("second call error %v, want ErrCircuitOpen", err)
	}
	if got := len(ps.recorded()); got != 1 {
		t.Fatalf("%d requests, want 1: the open circuit sends nothing", got)
	}
}

func TestOperationHooks_SlogOperationEndLogsNoContinuationQuery(t *testing.T) {
	ps := newPageServer(t,
		pageReply{status: http.StatusNotFound, body: `{"error":"not found"}`},
		pageReply{body: "[]", headers: map[string]string{"Link": `<https://elsewhere.example/999/boards.json?token=LINKMARK>; rel="next"`}},
		pageReply{status: http.StatusNotFound, body: `{"error":"not found"}`},
		pageReply{status: http.StatusUnprocessableEntity, body: `{"error":"name TEXTMARK is taken"}`},
	)
	var logs bytes.Buffer
	hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))
	account := operationHooksClient(t, ps.URL, hooks)

	_, err := account.Boards().ListPage(context.Background(), "", ps.URL+"/999/boards.json?token=QUERYMARK")
	if err == nil {
		t.Fatal("a continuation answered 404 succeeded")
	}
	_, err = account.Boards().ListPage(context.Background(), "", "")
	if err == nil {
		t.Fatal("a next link off the origin was handed out")
	}
	// A caller's absolute URL, which may be signed in its path.
	if _, _, err = account.Boards().List(context.Background(), ps.URL+"/999/signed/PATHMARK/boards.json"); err == nil {
		t.Fatal("an absolute list URL answered 404 succeeded")
	}
	// The API's own text in a 422.
	if _, _, err = account.Boards().Create(context.Background(), &generated.CreateBoardRequest{Name: "x"}); err == nil {
		t.Fatal("a create answered 422 succeeded")
	}
	out := logs.String()
	if got := strings.Count(out, "fizzy operation failed"); got != 4 {
		t.Fatalf("%d operation failures logged, want 4:\n%s", got, out)
	}
	if !strings.Contains(out, "code=not_found") || !strings.Contains(out, "status=404") {
		t.Fatalf("the 404 is not logged by its code and status:\n%s", out)
	}
	for _, marker := range []string{"QUERYMARK", "LINKMARK", "PATHMARK", "TEXTMARK"} {
		if strings.Contains(out, marker) {
			t.Fatalf("the log carries a continuation's query (%s)", marker)
		}
	}
}
