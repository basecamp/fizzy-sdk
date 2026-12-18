package fizzy

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// captureBody serves one JSON reply and records the request body it was sent.
func captureBody(t *testing.T, reply string) (*Client, *map[string]json.RawMessage) {
	t.Helper()
	got := map[string]json.RawMessage{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = map[string]json.RawMessage{}
		if err := json.NewDecoder(r.Body).Decode(&got); err != nil {
			t.Errorf("decode body: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(reply))
	}))
	t.Cleanup(server.Close)
	return NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}), &got
}

// TestUpdateCardClearDescription checks ClearDescription reaches the wire as
// "description": "", which Fizzy clears on, and that without it an empty
// Description is still unset (omitted, so Fizzy keeps the description).
func TestUpdateCardClearDescription(t *testing.T) {
	client, got := captureBody(t, `{"id":"c1","number":1}`)
	cards := client.ForAccount("999").Cards()

	cases := []struct {
		name string
		req  generated.UpdateCardRequest
		want map[string]string
	}{
		{"flag clears", generated.UpdateCardRequest{ClearDescription: true}, map[string]string{"description": `""`}},
		{"flag wins over a value", generated.UpdateCardRequest{Description: "<p>kept?</p>", ClearDescription: true, Title: "T"}, map[string]string{"description": `""`, "title": `"T"`}},
		{"empty value is unset", generated.UpdateCardRequest{Title: "T"}, map[string]string{"title": `"T"`}},
		{"value without flag is sent", generated.UpdateCardRequest{Description: "<p>new</p>"}, map[string]string{"description": `"\u003cp\u003enew\u003c/p\u003e"`}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := tc.req
			if _, _, err := cards.Update(context.Background(), "1", &req); err != nil {
				t.Fatalf("Update: %v", err)
			}
			assertBody(t, *got, tc.want)
		})
	}
}

// TestUpdateBoardClearPublicDescription checks ClearPublicDescription reaches
// the wire as "public_description": "", beside the board's other members.
func TestUpdateBoardClearPublicDescription(t *testing.T) {
	client, got := captureBody(t, `{"id":"b1"}`)
	allAccess := false
	req := &generated.UpdateBoardRequest{Name: "Board", AllAccess: &allAccess, UserIds: []string{}, ClearPublicDescription: true}
	if _, _, err := client.ForAccount("999").Boards().Update(context.Background(), "b1", req); err != nil {
		t.Fatalf("Update: %v", err)
	}
	assertBody(t, *got, map[string]string{"name": `"Board"`, "all_access": "false", "user_ids": "[]", "public_description": `""`})

	req = &generated.UpdateBoardRequest{Name: "Board"}
	if _, _, err := client.ForAccount("999").Boards().Update(context.Background(), "b1", req); err != nil {
		t.Fatalf("Update: %v", err)
	}
	assertBody(t, *got, map[string]string{"name": `"Board"`})
}

func assertBody(t *testing.T, got map[string]json.RawMessage, want map[string]string) {
	t.Helper()
	asStrings := map[string]string{}
	for k, v := range got {
		asStrings[k] = string(v)
	}
	if !reflect.DeepEqual(asStrings, want) {
		t.Fatalf("body = %v, want %v", asStrings, want)
	}
}

// TestClearFlagsRoundTrip checks a decoded request re-encodes as it came: a ""
// or null in a clearable member sets its flag, so the clear isn't lost to
// omitempty, and an absent one leaves the flag unset.
func TestClearFlagsRoundTrip(t *testing.T) {
	cases := []struct {
		in, out   string
		flag      bool
		value     string
		otherwise string
	}{
		{`{"description":""}`, `{"description":""}`, true, "", ""},
		{`{"description":null}`, `{"description":""}`, true, "", ""},
		{`{"title":"T"}`, `{"title":"T"}`, false, "", "T"},
		{`{"description":"<p>d</p>","title":"T"}`, `{"title":"T","description":"\u003cp\u003ed\u003c/p\u003e"}`, false, "<p>d</p>", "T"},
	}
	for _, tc := range cases {
		var req generated.UpdateCardRequest
		if err := json.Unmarshal([]byte(tc.in), &req); err != nil {
			t.Fatalf("%s: unmarshal: %v", tc.in, err)
		}
		if req.ClearDescription != tc.flag || req.Description != tc.value || req.Title != tc.otherwise {
			t.Errorf("%s decoded as %+v", tc.in, req)
		}
		out, err := json.Marshal(req)
		if err != nil {
			t.Fatalf("%s: marshal: %v", tc.in, err)
		}
		if string(out) != tc.out {
			t.Errorf("%s re-encoded as %s, want %s", tc.in, out, tc.out)
		}
	}

	// Decoding into a value keeps what the body doesn't mention, as
	// encoding/json does, and a value read unsets a stale flag.
	req := generated.UpdateBoardRequest{Name: "Kept", ClearPublicDescription: true}
	if err := json.Unmarshal([]byte(`{"public_description":"<p>p</p>"}`), &req); err != nil {
		t.Fatal(err)
	}
	if req.Name != "Kept" || req.ClearPublicDescription || req.PublicDescription != "<p>p</p>" {
		t.Errorf("merged decode = %+v", req)
	}
	req = generated.UpdateBoardRequest{ClearPublicDescription: true}
	if err := json.Unmarshal([]byte(`{"name":"N"}`), &req); err != nil {
		t.Fatal(err)
	}
	if !req.ClearPublicDescription || req.Name != "N" {
		t.Errorf("an absent member unset the flag: %+v", req)
	}

	if err := json.Unmarshal([]byte(`{"description":5}`), new(generated.UpdateCardRequest)); err == nil {
		t.Error("a number for description decoded without error")
	}
	if err := json.Unmarshal([]byte(`{"title":5}`), new(generated.UpdateCardRequest)); err == nil {
		t.Error("a number for title decoded without error")
	}
}
