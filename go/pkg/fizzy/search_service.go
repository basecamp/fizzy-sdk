// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"
	"net/url"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Search performs the Search operation on a search.
func (s *SearchService) Search(ctx context.Context, q *string) ([]generated.Card, *Response, error) {
	path := "/search.json"
	sep := "?"
	if q != nil {
		path += fmt.Sprintf("%sq=%s", sep, url.QueryEscape(*q))
		sep = "&"
	}
	resp, err := s.client.Get(ctx, path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// SearchPage reads one page of what Search reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// Search sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, and q and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or SearchPage fails with a usage error before any request.
func (s *SearchService) SearchPage(ctx context.Context, q *string, continuation string) (*Page[generated.Card], error) {
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.Search(ctx, q)
	})
}
