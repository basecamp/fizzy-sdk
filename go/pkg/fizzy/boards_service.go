// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a board.
func (s *BoardsService) Create(ctx context.Context, req *generated.CreateBoardRequest) (*generated.Board, *Response, error) {
	resp, err := s.client.Post(ctx, "/boards.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a board.
func (s *BoardsService) Delete(ctx context.Context, boardID string) (*Response, error) {
	return s.client.Delete(ctx, fmt.Sprintf("/boards/%s", boardID))
}

// Get returns a board.
func (s *BoardsService) Get(ctx context.Context, boardID string) (*generated.Board, *Response, error) {
	resp, err := s.client.Get(ctx, fmt.Sprintf("/boards/%s", boardID))
	if err != nil {
		return nil, nil, err
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// ListBoardAccesses returns board accesses.
func (s *BoardsService) ListBoardAccesses(ctx context.Context, boardID string, page *int64) (*generated.BoardAccesses, *Response, error) {
	path := fmt.Sprintf("/boards/%s/accesses.json", boardID)
	sep := "?"
	if page != nil {
		path += fmt.Sprintf("%spage=%d", sep, *page)
		sep = "&"
	}
	resp, err := s.client.Get(ctx, path)
	if err != nil {
		return nil, nil, err
	}
	var result generated.BoardAccesses
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// List returns boards.
func (s *BoardsService) List(ctx context.Context, path string) ([]generated.Board, *Response, error) {
	if path == "" {
		path = "/boards.json"
	}
	resp, err := s.client.Get(ctx, path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Board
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
func (s *BoardsService) ListPage(ctx context.Context, path string, continuation string) (*Page[generated.Board], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Board, *Response, error) {
		return s.List(ctx, path)
	})
}

// ListClosed returns closed cards.
func (s *BoardsService) ListClosed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/closed.json", boardID)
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

// ListClosedPage reads one page of what ListClosed reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListClosed sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, and boardID, path and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or ListClosedPage fails with a usage error before any request.
// For the first page, path must be an API path, not an absolute URL: a URL
// is read only as a continuation, whose origin is checked.
func (s *BoardsService) ListClosedPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListClosed(ctx, boardID, path)
	})
}

// ListPostponed returns postponed cards.
func (s *BoardsService) ListPostponed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/not_now.json", boardID)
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

// ListPostponedPage reads one page of what ListPostponed reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListPostponed sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, and boardID, path and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or ListPostponedPage fails with a usage error before any request.
// For the first page, path must be an API path, not an absolute URL: a URL
// is read only as a continuation, whose origin is checked.
func (s *BoardsService) ListPostponedPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListPostponed(ctx, boardID, path)
	})
}

// ListStream returns streams.
func (s *BoardsService) ListStream(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/stream.json", boardID)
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

// ListStreamPage reads one page of what ListStream reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListStream sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, and boardID, path and any filters are ignored. It must be an absolute URL on the
// client's base-URL origin, or ListStreamPage fails with a usage error before any request.
// For the first page, path must be an API path, not an absolute URL: a URL
// is read only as a continuation, whose origin is checked.
func (s *BoardsService) ListStreamPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if continuation == "" {
		if err := checkPagePath(path); err != nil {
			return nil, err
		}
	}
	return readPage(ctx, s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListStream(ctx, boardID, path)
	})
}

// Publish performs the Publish operation on a board.
func (s *BoardsService) Publish(ctx context.Context, boardID string) (*Response, error) {
	resp, err := s.client.Post(WithIdempotent(ctx), fmt.Sprintf("/boards/%s/publication.json", boardID), nil)
	return resp, err
}

// Unpublish performs the Unpublish operation on a board.
func (s *BoardsService) Unpublish(ctx context.Context, boardID string) (*Response, error) {
	return s.client.Delete(ctx, fmt.Sprintf("/boards/%s/publication.json", boardID))
}

// Update updates a board.
func (s *BoardsService) Update(ctx context.Context, boardID string, req *generated.UpdateBoardRequest) (*generated.Board, *Response, error) {
	resp, err := s.client.Patch(ctx, fmt.Sprintf("/boards/%s", boardID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// UpdateEntropy updates an entropy.
func (s *BoardsService) UpdateEntropy(ctx context.Context, boardID string, req *generated.UpdateBoardEntropyRequest) (*generated.Board, *Response, error) {
	resp, err := s.client.Put(ctx, fmt.Sprintf("/boards/%s/entropy.json", boardID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// UpdateInvolvement updates an involvement.
func (s *BoardsService) UpdateInvolvement(ctx context.Context, boardID string, req *generated.UpdateBoardInvolvementRequest) (*Response, error) {
	resp, err := s.client.Patch(ctx, fmt.Sprintf("/boards/%s/involvement.json", boardID), req)
	return resp, err
}
