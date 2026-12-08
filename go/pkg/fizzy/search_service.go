// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"
	"net/url"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Search performs the Search operation on a search.
func (s *SearchService) Search(ctx context.Context, q *string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "SearchCards", OperationInfo{Service: "Search", Operation: "Search", ResourceType: "searchcards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.search(ctx, q)
}

// search is Search without its operation hooks, for SearchPage, which runs it
// inside its own operation.
func (s *SearchService) search(ctx context.Context, q *string) ([]generated.Card, *Response, error) {
	path := "/search.json"
	sep := "?"
	if q != nil {
		path += fmt.Sprintf("%sq=%s", sep, url.QueryEscape(*q))
		sep = "&"
	}
	resp, err := s.client.Get(withOperation(ctx, "SearchCards"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. SearchPage fails either way with a
// usage error before any request.
// q is required only without a continuation: nil there is a usage error
// before any request; with a continuation it is ignored.
func (s *SearchService) SearchPage(ctx context.Context, q *string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "SearchCards", OperationInfo{Service: "Search", Operation: "Search", ResourceType: "searchcards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if continuation == "" && q == nil {
		return nil, ErrUsage("SearchPage: q is required without a continuation")
	}
	return readPage(withOperation(ctx, "SearchCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.search(ctx, q)
	})
}
