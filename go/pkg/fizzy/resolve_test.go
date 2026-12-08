package fizzy

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

type resolveVectors struct {
	Defaults struct {
		BaseURL   string `json:"base_url"`
		AccountID string `json:"account_id"`
	} `json:"defaults"`
	Cases []struct {
		Name      string   `json:"name"`
		URL       string   `json:"url"`
		BaseURL   string   `json:"base_url"`
		AccountID string   `json:"account_id"`
		Origins   []string `json:"origins"`
		Expect    struct {
			Outcome   string            `json:"outcome"`
			AccountID string            `json:"account_id"`
			Kind      string            `json:"kind"`
			Operation string            `json:"operation"`
			Params    []json.RawMessage `json:"params"`
			Anchor    string            `json:"anchor"`
		} `json:"expect"`
	} `json:"cases"`
}

// TestResolveURLVectors runs every case in conformance/vectors/url-resolution.json.
func TestResolveURLVectors(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "conformance", "vectors", "url-resolution.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v resolveVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Cases) == 0 {
		t.Fatal("no cases")
	}
	for _, tc := range v.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			base, account := v.Defaults.BaseURL, v.Defaults.AccountID
			if tc.BaseURL != "" {
				base = tc.BaseURL
			}
			if tc.AccountID != "" {
				account = tc.AccountID
			}
			ac := NewClient(&Config{BaseURL: base}, &StaticTokenProvider{Token: "test"}).ForAccount(account)
			got, err := ac.ResolveURL(tc.URL, WithOrigins(tc.Origins...))
			if tc.Expect.Outcome == "origins_error" {
				var fe *Error
				if !errors.As(err, &fe) || fe.Code != CodeUsage {
					t.Fatalf("want a usage error, got %+v, %v", got, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if string(got.Outcome) != tc.Expect.Outcome || got.AccountID != tc.Expect.AccountID {
				t.Fatalf("got %s/%q, want %s/%q", got.Outcome, got.AccountID, tc.Expect.Outcome, tc.Expect.AccountID)
			}
			if tc.Expect.Outcome != "resource" {
				if got.Resource != nil {
					t.Fatalf("a %s carries a resource: %+v", got.Outcome, got.Resource)
				}
				return
			}
			r := got.Resource
			if string(r.Kind) != tc.Expect.Kind || r.Operation != tc.Expect.Operation || r.Anchor != tc.Expect.Anchor {
				t.Fatalf("got %+v, want %s %s anchor %q", r, tc.Expect.Kind, tc.Expect.Operation, tc.Expect.Anchor)
			}
			if len(r.Params) != len(tc.Expect.Params) {
				t.Fatalf("params %+v, want %d", r.Params, len(tc.Expect.Params))
			}
			for i, raw := range tc.Expect.Params {
				var pair [2]json.RawMessage
				if err := json.Unmarshal(raw, &pair); err != nil {
					t.Fatal(err)
				}
				var name string
				_ = json.Unmarshal(pair[0], &name)
				want := ""
				var n int64
				if json.Unmarshal(pair[1], &n) == nil {
					want = strconv.FormatInt(n, 10)
				} else {
					_ = json.Unmarshal(pair[1], &want)
				}
				if r.Params[i].Name != name || r.Params[i].Value != want {
					t.Fatalf("param %d = %+v, want %s=%s", i, r.Params[i], name, want)
				}
			}
		})
	}
}

// The route table is the generated one, and every kind's operation is a
// registered operation.
func TestResourceRoutesNameOperations(t *testing.T) {
	if len(resourceRoutes) == 0 {
		t.Fatal("empty route table")
	}
	for _, r := range resourceRoutes {
		if _, ok := URLRouteByOperation(r.operation); !ok {
			t.Errorf("%s names %s, which no route serves", r.kind, r.operation)
		}
	}
}

// A resolved reference reads through the generated service it names.
func ExampleAccountClient_ResolveURL() {
	ac := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, &StaticTokenProvider{Token: "t"}).ForAccount("1234567")
	got, _ := ac.ResolveURL("https://app.fizzy.do/1234567/cards/42#comment_03f5v9zo9qlcwwpyc0ascnikz")
	if got.Outcome == ResolvedResource && got.Resource.Kind == ResourceKindCard {
		number, _ := got.Resource.Param("cardNumber")
		fmt.Println(number, got.Resource.Anchor)
		// ac.Cards().Get(ctx, number), and ac.Comments().Get(ctx, number, got.Resource.Anchor)
	}
	// Output: 42 03f5v9zo9qlcwwpyc0ascnikz
}
