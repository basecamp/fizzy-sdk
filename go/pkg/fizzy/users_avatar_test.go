package fizzy

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// UpdateUser carries the avatar as the signed id of an upload, and a body with
// only one of name and avatar sends only that key: a blank name is a 422.
func TestUsersUpdateSendsOnlyTheFieldsGiven(t *testing.T) {
	cases := []struct {
		name string
		req  generated.UpdateUserRequest
		want map[string]any
	}{
		{"avatar alone", generated.UpdateUserRequest{Avatar: "signed-123"}, map[string]any{"avatar": "signed-123"}},
		{"name alone", generated.UpdateUserRequest{Name: "Kevin"}, map[string]any{"name": "Kevin"}},
		{"both", generated.UpdateUserRequest{Name: "Kevin", Avatar: "signed-123"}, map[string]any{"name": "Kevin", "avatar": "signed-123"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var got map[string]any
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodPatch || r.URL.Path != "/999/users/u1" {
					t.Errorf("request = %s %s, want PATCH /999/users/u1", r.Method, r.URL.Path)
				}
				raw, _ := io.ReadAll(r.Body)
				if err := json.Unmarshal(raw, &got); err != nil {
					t.Errorf("body %q: %v", raw, err)
				}
				w.Header().Set("Content-Type", "application/json")
				_, _ = io.WriteString(w, `{"id":"u1","name":"Kevin","role":"member","active":true,"email_address":"k@example.com","created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.example/999/users/u1","avatar_url":"https://fizzy.example/999/users/u1/avatar"}`)
			}))
			defer server.Close()

			client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"})
			user, _, err := client.ForAccount("999").Users().Update(context.Background(), "u1", &tc.req)
			if err != nil {
				t.Fatalf("Update: %v", err)
			}
			if user.Id != "u1" {
				t.Errorf("user id = %q, want u1", user.Id)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("body = %v, want %v", got, tc.want)
			}
		})
	}
}
