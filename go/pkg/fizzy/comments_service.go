// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a comment.
func (s *CommentsService) Create(ctx context.Context, cardNumber string, req *generated.CreateCommentRequest) (_ *generated.Comment, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateComment", OperationInfo{Service: "Comments", Operation: "Create", ResourceType: "comment", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateComment"), fmt.Sprintf("/cards/%s/comments.json", cardNumber), req)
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
func (s *CommentsService) Delete(ctx context.Context, cardNumber string, commentID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteComment", OperationInfo{Service: "Comments", Operation: "Delete", ResourceType: "comment", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteComment"), fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID))
}

// Get returns a comment.
func (s *CommentsService) Get(ctx context.Context, cardNumber string, commentID string) (_ *generated.Comment, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetComment", OperationInfo{Service: "Comments", Operation: "Get", ResourceType: "comment", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetComment"), fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID))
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
func (s *CommentsService) List(ctx context.Context, cardNumber string, path string) (_ []generated.Comment, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListComments", OperationInfo{Service: "Comments", Operation: "List", ResourceType: "comments", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, cardNumber, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *CommentsService) list(ctx context.Context, cardNumber string, path string) ([]generated.Comment, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/cards/%s/comments.json", cardNumber)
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
func (s *CommentsService) ListPage(ctx context.Context, cardNumber string, path string, continuation string) (_ *Page[generated.Comment], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListComments", OperationInfo{Service: "Comments", Operation: "List", ResourceType: "comments", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListComments"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Comment, *Response, error) {
		return s.list(ctx, cardNumber, path)
	})
}

// Update updates a comment.
func (s *CommentsService) Update(ctx context.Context, cardNumber string, commentID string, req *generated.UpdateCommentRequest) (_ *generated.Comment, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateComment", OperationInfo{Service: "Comments", Operation: "Update", ResourceType: "comment", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateComment"), fmt.Sprintf("/cards/%s/comments/%s", cardNumber, commentID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Comment
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
