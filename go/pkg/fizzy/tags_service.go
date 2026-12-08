// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// List returns tags.
func (s *TagsService) List(ctx context.Context, path string) (_ []generated.Tag, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListTags", OperationInfo{Service: "Tags", Operation: "List", ResourceType: "tags", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *TagsService) list(ctx context.Context, path string) ([]generated.Tag, *Response, error) {
	if path == "" {
		path = "/tags.json"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListTags"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *TagsService) ListPage(ctx context.Context, path string, continuation string) (_ *Page[generated.Tag], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListTags", OperationInfo{Service: "Tags", Operation: "List", ResourceType: "tags", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListTags"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Tag, *Response, error) {
		return s.list(ctx, path)
	})
}
