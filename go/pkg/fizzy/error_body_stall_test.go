package fizzy

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// An error body that fills MaxErrorBodyBytes exactly and then stalls (the
// server holds the connection, the body unended) ends at the limit: its
// status maps at once, rather than the read waiting for a byte past it.
func TestAnErrorBodyThatFillsItsLimitAndStallsEndsThere(t *testing.T) {
	for _, tc := range []struct {
		status int
		code   string
	}{
		{http.StatusUnprocessableEntity, CodeValidation},
		{http.StatusConflict, CodeAPI},
	} {
		t.Run(http.StatusText(tc.status), func(t *testing.T) {
			release := make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				_, _ = w.Write(bytes.Repeat([]byte(" "), int(MaxErrorBodyBytes)))
				w.(http.Flusher).Flush()
				select {
				case <-release:
				case <-r.Context().Done():
				}
			}))
			defer server.Close()
			defer close(release)

			client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
				WithTimeout(5*time.Second), WithMaxRetries(1))
			start := time.Now()
			_, err := client.Get(context.Background(), "/cards/1")
			if elapsed := time.Since(start); elapsed > 3*time.Second {
				t.Errorf("took %v: the read waited past the limit", elapsed)
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != tc.code || apiErr.HTTPStatus != tc.status {
				t.Fatalf("err = %v, want %s with status %d", err, tc.code, tc.status)
			}
		})
	}
}
