// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a comment.
func (s *CommentsService) Create(ctx context.Context, cardNumber string, req *generated.CreateCommentRequest) (*generated.Comment, *Response, error) {
	path, err := renderPath("CreateComment", "/cards/%s/comments.json", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreateComment"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Comment
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a comment.
func (s *CommentsService) Delete(ctx context.Context, cardNumber string, commentID string) (*Response, error) {
	path, err := renderPath("DeleteComment", "/cards/%s/comments/%s", cardNumber, commentID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteComment"), path)
}

// Get returns a comment.
func (s *CommentsService) Get(ctx context.Context, cardNumber string, commentID string) (*generated.Comment, *Response, error) {
	path, err := renderPath("GetComment", "/cards/%s/comments/%s", cardNumber, commentID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetComment"), path)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Comment
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// List returns comments.
func (s *CommentsService) List(ctx context.Context, cardNumber string, path string) ([]generated.Comment, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListComments", "/cards/%s/comments.json", cardNumber); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListComments"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Comment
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
// the first page's request, built from this call's account and cardNumber and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *CommentsService) ListPage(ctx context.Context, cardNumber string, path string, continuation string) (*Page[generated.Comment], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListComments"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Comment, *Response, error) {
		return s.List(ctx, cardNumber, path)
	})
}

// Update updates a comment.
func (s *CommentsService) Update(ctx context.Context, cardNumber string, commentID string, req *generated.UpdateCommentRequest) (*generated.Comment, *Response, error) {
	path, err := renderPath("UpdateComment", "/cards/%s/comments/%s", cardNumber, commentID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateComment"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Comment
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
