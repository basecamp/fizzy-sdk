// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// List returns tags.
func (s *TagsService) List(ctx context.Context, path string) ([]generated.Tag, *Response, error) {
	if path == "" {
		path = "/tags.json"
	}
	resp, err := s.client.Get(ctx, path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Tag
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// ListPage reads one page of what List reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// List sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, and path and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or ListPage fails with a usage error before any request.
// For the first page, path must be an API path, not an absolute URL: a URL
// is read only as a continuation, whose origin is checked.
func (s *TagsService) ListPage(ctx context.Context, path string, continuation string) (*Page[generated.Tag], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Tag, *Response, error) {
		return s.List(ctx, path)
	})
}
