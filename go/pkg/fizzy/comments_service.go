// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a comment.
func (s *CommentsService) Create(ctx context.Context, cardNumber string, req *generated.CreateCommentRequest) (*generated.Comment, *Response, error) {
	resp, err := s.client.Post(ctx, fmt.Sprintf("/cards/%s/comments.json", cardNumber), req)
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
	return s.client.Delete(ctx, fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID))
}

// Get returns a comment.
func (s *CommentsService) Get(ctx context.Context, cardNumber string, commentID string) (*generated.Comment, *Response, error) {
	resp, err := s.client.Get(ctx, fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID))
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
		path = fmt.Sprintf("/cards/%s/comments.json", cardNumber)
	}
	resp, err := s.client.Get(ctx, path)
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
// verbatim, and cardNumber, path and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or ListPage fails with a usage error before any request.
// For the first page, path must be an API path, not an absolute URL: a URL
// is read only as a continuation, whose origin is checked.
func (s *CommentsService) ListPage(ctx context.Context, cardNumber string, path string, continuation string) (*Page[generated.Comment], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Comment, *Response, error) {
		return s.List(ctx, cardNumber, path)
	})
}

// Update updates a comment.
func (s *CommentsService) Update(ctx context.Context, cardNumber string, commentID string, req *generated.UpdateCommentRequest) (*generated.Comment, *Response, error) {
	resp, err := s.client.Patch(ctx, fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Comment
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
