package fizzy

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func validationErrorFor(t *testing.T, body string) *Error {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("X-Request-Id", "req-422")
		w.WriteHeader(http.StatusUnprocessableEntity)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(server.Close)
	cards := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999").Cards()
	_, err := cards.Close(context.Background(), "1")
	var sdkErr *Error
	if !errors.As(err, &sdkErr) {
		t.Fatalf("expected *Error, got %T: %v", err, err)
	}
	if sdkErr.Code != CodeValidation || sdkErr.HTTPStatus != 422 || sdkErr.RequestID != "req-422" {
		t.Fatalf("got code %q status %d request %q, want validation 422 req-422", sdkErr.Code, sdkErr.HTTPStatus, sdkErr.RequestID)
	}
	return sdkErr
}

func TestValidationErrorKeepsFieldErrors(t *testing.T) {
	body := `{"title":["can't be blank","is too short"],"avatar":["must be a JPEG, PNG, GIF, or WebP image"]}`
	err := validationErrorFor(t, body)
	want := "avatar: must be a JPEG, PNG, GIF, or WebP image; title: can't be blank, is too short"
	if err.Message != want {
		t.Errorf("Message = %q, want %q", err.Message, want)
	}
	if err.Body != body {
		t.Errorf("Body = %q, want the response body", err.Body)
	}
}

func TestValidationErrorPrefersTheServersMessage(t *testing.T) {
	cases := map[string]string{
		`{"error":"Name can't be blank"}`:                    "Name can't be blank",
		`{"message":"Name can't be blank","name":["blank"]}`: "Name can't be blank",
		`{"error":"first","message":"second"}`:               "first",
	}
	for body, want := range cases {
		if got := validationErrorFor(t, body).Message; got != want {
			t.Errorf("body %s: Message = %q, want %q", body, got, want)
		}
	}
}

// A field Rails happens to call "message" or "error" is a field like any
// other when its value is a list, not the server's message.
func TestValidationErrorReadsListValuedMessageAsAField(t *testing.T) {
	if got, want := validationErrorFor(t, `{"message":["can't be blank"]}`).Message, "message: can't be blank"; got != want {
		t.Errorf("Message = %q, want %q", got, want)
	}
}

// The body-to-message table every SDK's unit tests share.
func TestValidationErrorMessageTable(t *testing.T) {
	cases := []struct{ body, want string }{
		{`{"title":["can't be blank","is too short"],"avatar":["must be a JPEG, PNG, GIF, or WebP image"]}`, "avatar: must be a JPEG, PNG, GIF, or WebP image; title: can't be blank, is too short"},
		{`{"error":"Name can't be blank"}`, "Name can't be blank"},
		{`{"message":"Name can't be blank","name":["blank"]}`, "Name can't be blank"},
		{`{"error":"first","message":"second"}`, "first"},
		{`{"message":["can't be blank"]}`, "message: can't be blank"},
		{`{"error":"","name":"is taken"}`, "name: is taken"},
		{`{"error":3,"title":["a",3],"name":["b",null,""]}`, "name: b"},
		{``, "Validation failed"},
		{`not json`, "Validation failed"},
		{`{}`, "Validation failed"},
		{`{"base":[]}`, "Validation failed"},
		{`{"count":3}`, "Validation failed"},
		{`[]`, "Validation failed"},
		{`null`, "Validation failed"},
	}
	for _, tc := range cases {
		if got := validationErrorFor(t, tc.body).Message; got != tc.want {
			t.Errorf("body %s: Message = %q, want %q", tc.body, got, tc.want)
		}
	}
}

func TestValidationErrorWithoutDetails(t *testing.T) {
	for _, body := range []string{"", "not json", "{}", `{"base":[]}`, `{"count":3}`, "[]"} {
		err := validationErrorFor(t, body)
		if err.Message != "Validation failed" {
			t.Errorf("body %q: Message = %q, want %q", body, err.Message, "Validation failed")
		}
		if err.Body != body {
			t.Errorf("body %q: Body = %q", body, err.Body)
		}
	}
}

func TestValidationErrorMessageIsTruncated(t *testing.T) {
	long := strings.Repeat("x", 2*MaxErrorMessageBytes)
	want := "title: " + strings.Repeat("x", MaxErrorMessageBytes-len("title: ")-3) + "..."
	if got := validationErrorFor(t, `{"title":["`+long+`"]}`).Message; got != want {
		t.Errorf("Message = %q (%d bytes), want %q", got, len(got), want)
	}
}
