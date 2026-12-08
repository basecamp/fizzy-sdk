// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a board.
func (s *BoardsService) Create(ctx context.Context, req *generated.CreateBoardRequest) (_ *generated.Board, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateBoard", OperationInfo{Service: "Boards", Operation: "Create", ResourceType: "board", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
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
func (s *BoardsService) Delete(ctx context.Context, boardID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteBoard", OperationInfo{Service: "Boards", Operation: "Delete", ResourceType: "board", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteBoard"), fmt.Sprintf("/boards/%s", boardID))
}

// Get returns a board.
func (s *BoardsService) Get(ctx context.Context, boardID string) (_ *generated.Board, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetBoard", OperationInfo{Service: "Boards", Operation: "Get", ResourceType: "board", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetBoard"), fmt.Sprintf("/boards/%s", boardID))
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
func (s *BoardsService) ListBoardAccesses(ctx context.Context, boardID string, page *int64) (_ *generated.BoardAccesses, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListBoardAccesses", OperationInfo{Service: "Boards", Operation: "ListBoardAccesses", ResourceType: "board_accesses", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	path := fmt.Sprintf("/boards/%s/accesses.json", boardID)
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
func (s *BoardsService) List(ctx context.Context, path string) (_ []generated.Board, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListBoards", OperationInfo{Service: "Boards", Operation: "List", ResourceType: "boards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *BoardsService) list(ctx context.Context, path string) ([]generated.Board, *Response, error) {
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
func (s *BoardsService) ListPage(ctx context.Context, path string, continuation string) (_ *Page[generated.Board], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListBoards", OperationInfo{Service: "Boards", Operation: "List", ResourceType: "boards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListBoards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Board, *Response, error) {
		return s.list(ctx, path)
	})
}

// ListClosed returns closed cards.
func (s *BoardsService) ListClosed(ctx context.Context, boardID string, path string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListClosedCards", OperationInfo{Service: "Boards", Operation: "ListClosed", ResourceType: "closed_cards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listClosed(ctx, boardID, path)
}

// listClosed is ListClosed without its operation hooks, for ListClosedPage, which runs it
// inside its own operation.
func (s *BoardsService) listClosed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/closed.json", boardID)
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
func (s *BoardsService) ListClosedPage(ctx context.Context, boardID string, path string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListClosedCards", OperationInfo{Service: "Boards", Operation: "ListClosed", ResourceType: "closed_cards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListClosedCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.listClosed(ctx, boardID, path)
	})
}

// ListPostponed returns postponed cards.
func (s *BoardsService) ListPostponed(ctx context.Context, boardID string, path string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListPostponedCards", OperationInfo{Service: "Boards", Operation: "ListPostponed", ResourceType: "postponed_cards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listPostponed(ctx, boardID, path)
}

// listPostponed is ListPostponed without its operation hooks, for ListPostponedPage, which runs it
// inside its own operation.
func (s *BoardsService) listPostponed(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/not_now.json", boardID)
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
func (s *BoardsService) ListPostponedPage(ctx context.Context, boardID string, path string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListPostponedCards", OperationInfo{Service: "Boards", Operation: "ListPostponed", ResourceType: "postponed_cards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListPostponedCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.listPostponed(ctx, boardID, path)
	})
}

// ListStream returns streams.
func (s *BoardsService) ListStream(ctx context.Context, boardID string, path string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListStreamCards", OperationInfo{Service: "Boards", Operation: "ListStream", ResourceType: "stream_cards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listStream(ctx, boardID, path)
}

// listStream is ListStream without its operation hooks, for ListStreamPage, which runs it
// inside its own operation.
func (s *BoardsService) listStream(ctx context.Context, boardID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/stream.json", boardID)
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
func (s *BoardsService) ListStreamPage(ctx context.Context, boardID string, path string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListStreamCards", OperationInfo{Service: "Boards", Operation: "ListStream", ResourceType: "stream_cards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListStreamCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.listStream(ctx, boardID, path)
	})
}

// Publish performs the Publish operation on a board.
func (s *BoardsService) Publish(ctx context.Context, boardID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "PublishBoard", OperationInfo{Service: "Boards", Operation: "Publish", ResourceType: "publishboard", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "PublishBoard")), fmt.Sprintf("/boards/%s/publication.json", boardID), nil)
	return resp, err
}

// Unpublish performs the Unpublish operation on a board.
func (s *BoardsService) Unpublish(ctx context.Context, boardID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UnpublishBoard", OperationInfo{Service: "Boards", Operation: "Unpublish", ResourceType: "unpublishboard", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "UnpublishBoard"), fmt.Sprintf("/boards/%s/publication.json", boardID))
}

// Update updates a board.
func (s *BoardsService) Update(ctx context.Context, boardID string, req *generated.UpdateBoardRequest) (_ *generated.Board, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateBoard", OperationInfo{Service: "Boards", Operation: "Update", ResourceType: "board", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateBoard"), fmt.Sprintf("/boards/%s", boardID), req)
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
func (s *BoardsService) UpdateEntropy(ctx context.Context, boardID string, req *generated.UpdateBoardEntropyRequest) (_ *generated.Board, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateBoardEntropy", OperationInfo{Service: "Boards", Operation: "UpdateEntropy", ResourceType: "board_entropy", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Put(withOperation(ctx, "UpdateBoardEntropy"), fmt.Sprintf("/boards/%s/entropy.json", boardID), req)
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
func (s *BoardsService) UpdateInvolvement(ctx context.Context, boardID string, req *generated.UpdateBoardInvolvementRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateBoardInvolvement", OperationInfo{Service: "Boards", Operation: "UpdateInvolvement", ResourceType: "board_involvement", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateBoardInvolvement"), fmt.Sprintf("/boards/%s/involvement.json", boardID), req)
	return resp, err
}
