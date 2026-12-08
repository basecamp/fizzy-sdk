package fizzy

// x-fizzy-no-content-success: UpdateBoard answers 200 with the board, or 204
// with an empty body when the update removes the caller's own access. The
// generated method returns the decoded board on the first and nil, with no
// error, on the second: never a decode error, never a zero-valued board.

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

func updateBoardServer(t *testing.T, status int, body string) (*AccountClient, *[]string) {
	t.Helper()
	var bodies []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPatch || r.URL.Path != "/999/boards/42" {
			t.Errorf("request %s %s, want PATCH /999/boards/42", r.Method, r.URL.Path)
		}
		b, _ := io.ReadAll(r.Body)
		bodies = append(bodies, string(b))
		if body != "" {
			w.Header().Set("Content-Type", "application/json")
		}
		w.WriteHeader(status)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(server.Close)
	return NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999"), &bodies
}

func TestUpdateBoard_200ReturnsTheDecodedBoard(t *testing.T) {
	account, _ := updateBoardServer(t, http.StatusOK,
		`{"id":"42","name":"Renamed","all_access":false,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/42"}`)
	name := "Renamed"
	board, resp, err := account.Boards().Update(context.Background(), "42", &generated.UpdateBoardRequest{Name: name})
	if err != nil {
		t.Fatal(err)
	}
	if board == nil {
		t.Fatal("200 returned no board")
	}
	if board.Id != "42" || board.Name != "Renamed" {
		t.Errorf("board = %+v", board)
	}
	if resp == nil || resp.StatusCode != http.StatusOK {
		t.Errorf("resp = %+v, want status 200", resp)
	}
}

func TestUpdateBoard_204WithEmptyBodyReturnsNoBoardAndNoError(t *testing.T) {
	account, bodies := updateBoardServer(t, http.StatusNoContent, "")
	allAccess := false
	board, resp, err := account.Boards().Update(context.Background(), "42",
		&generated.UpdateBoardRequest{AllAccess: &allAccess, UserIds: []string{"7"}})
	if err != nil {
		t.Fatalf("204 is a success, got %v", err)
	}
	if board != nil {
		t.Fatalf("204 returned a board %+v, want nil", board)
	}
	if resp == nil || resp.StatusCode != http.StatusNoContent {
		t.Errorf("resp = %+v, want status 204", resp)
	}
	if len(*bodies) != 1 {
		t.Fatalf("%d requests, want 1", len(*bodies))
	}
}

// Under a caller's executor the 204 reaches the generated method the same way.
func TestUpdateBoard_204UnderAnExecutorReturnsNoBoard(t *testing.T) {
	f := &fakeExecutor{respond: always(http.StatusNoContent, "")} //nolint:bodyclose // the SDK closes each answer
	_, account := executorAccount(t, f)
	board, resp, err := account.Boards().Update(context.Background(), "42", &generated.UpdateBoardRequest{})
	if err != nil || board != nil {
		t.Fatalf("board=%+v err=%v, want nil and nil", board, err)
	}
	if resp == nil || resp.StatusCode != http.StatusNoContent {
		t.Errorf("resp = %+v, want status 204", resp)
	}

	f = &fakeExecutor{respond: always(http.StatusOK, `{"id":"42","name":"Kept"}`)} //nolint:bodyclose // the SDK closes each answer
	_, account = executorAccount(t, f)
	board, _, err = account.Boards().Update(context.Background(), "42", &generated.UpdateBoardRequest{})
	if err != nil || board == nil || board.Name != "Kept" {
		t.Fatalf("200 under an executor: board=%+v err=%v", board, err)
	}
}
