// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"
	"net/http"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a board.
func (s *BoardsService) Create(ctx context.Context, req *generated.CreateBoardRequest) (*generated.Board, *Response, error) {
	resp, err := s.client.Post(withOperation(ctx, "CreateBoard"), "/boards.json", req)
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
	path, err := renderPath("DeleteBoard", "/boards/%s", boardID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteBoard"), path)
}

// Get returns a board.
func (s *BoardsService) Get(ctx context.Context, boardID string) (*generated.Board, *Response, error) {
	path, err := renderPath("GetBoard", "/boards/%s", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetBoard"), path)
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
	path, err := renderPath("ListBoardAccesses", "/boards/%s/accesses.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	sep := "?"
	if page != nil {
		path += fmt.Sprintf("%spage=%d", sep, *page)
		sep = "&"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListBoardAccesses"), path)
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
	resp, err := s.client.Get(withOperation(ctx, "ListBoards"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *BoardsService) ListPage(ctx context.Context, path string, continuation string) (*Page[generated.Board], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListBoards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Board, *Response, error) {
		return s.List(ctx, path)
	})
}

// ListClosed returns closed cards.
func (s *BoardsService) ListClosed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListClosedCards", "/boards/%s/columns/closed.json", boardID); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListClosedCards"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and boardID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListClosedPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *BoardsService) ListClosedPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListClosedCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListClosed(ctx, boardID, path)
	})
}

// ListPostponed returns postponed cards.
func (s *BoardsService) ListPostponed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListPostponedCards", "/boards/%s/columns/not_now.json", boardID); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListPostponedCards"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and boardID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListPostponedPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *BoardsService) ListPostponedPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListPostponedCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListPostponed(ctx, boardID, path)
	})
}

// ListStream returns streams.
func (s *BoardsService) ListStream(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListStreamCards", "/boards/%s/columns/stream.json", boardID); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListStreamCards"), path)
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
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and boardID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListStreamPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *BoardsService) ListStreamPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Card], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListStreamCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListStream(ctx, boardID, path)
	})
}

// Publish performs the Publish operation on a board.
func (s *BoardsService) Publish(ctx context.Context, boardID string) (*generated.Board, *Response, error) {
	path, err := renderPath("PublishBoard", "/boards/%s/publication.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "PublishBoard")), path, nil)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Unpublish performs the Unpublish operation on a board.
func (s *BoardsService) Unpublish(ctx context.Context, boardID string) (*Response, error) {
	path, err := renderPath("UnpublishBoard", "/boards/%s/publication.json", boardID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "UnpublishBoard"), path)
}

// Update updates a board.
// Returns no board (nil) when the update removes the caller's own access to the board.
func (s *BoardsService) Update(ctx context.Context, boardID string, req *generated.UpdateBoardRequest) (*generated.Board, *Response, error) {
	path, err := renderPath("UpdateBoard", "/boards/%s", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateBoard"), path, req)
	if err != nil {
		return nil, nil, err
	}
	if resp.StatusCode == http.StatusNoContent {
		return nil, resp, nil
	}
	var result generated.Board
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// UpdateEntropy updates an entropy.
func (s *BoardsService) UpdateEntropy(ctx context.Context, boardID string, req *generated.UpdateBoardEntropyRequest) (*generated.Board, *Response, error) {
	path, err := renderPath("UpdateBoardEntropy", "/boards/%s/entropy.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Put(withOperation(ctx, "UpdateBoardEntropy"), path, req)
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
	path, err := renderPath("UpdateBoardInvolvement", "/boards/%s/involvement.json", boardID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateBoardInvolvement"), path, req)
	return resp, err
}
