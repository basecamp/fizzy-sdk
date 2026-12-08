// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Assign performs the Assign operation on a card.
func (s *CardsService) Assign(ctx context.Context, cardNumber string, req *generated.AssignCardRequest) (*Response, error) {
	path, err := renderPath("AssignCard", "/cards/%s/assignments.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "AssignCard"), path, req)
	return resp, err
}

// Close performs the Close operation on a card.
func (s *CardsService) Close(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("CloseCard", "/cards/%s/closure.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "CloseCard")), path, nil)
	return resp, err
}

// Create creates a card.
func (s *CardsService) Create(ctx context.Context, req *generated.CreateCardRequest) (*generated.Card, *Response, error) {
	resp, err := s.client.Post(withOperation(ctx, "CreateCard"), "/cards.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a card.
func (s *CardsService) Delete(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("DeleteCard", "/cards/%s", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteCard"), path)
}

// DeleteImage deletes an image.
func (s *CardsService) DeleteImage(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("DeleteCardImage", "/cards/%s/image.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteCardImage"), path)
}

// Get returns a card.
func (s *CardsService) Get(ctx context.Context, cardNumber string) (*generated.Card, *Response, error) {
	path, err := renderPath("GetCard", "/cards/%s", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetCard"), path)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Gold performs the Gold operation on a card.
func (s *CardsService) Gold(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("GoldCard", "/cards/%s/goldness.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "GoldCard")), path, nil)
	return resp, err
}

// ListActivities returns activities.
func (s *CardsService) ListActivities(ctx context.Context, path string) ([]generated.Activity, *Response, error) {
	if path == "" {
		path = "/activities.json"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListActivities"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Activity
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// ListActivitiesPage reads one page of what ListActivities reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListActivities sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListActivitiesPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *CardsService) ListActivitiesPage(ctx context.Context, path string, continuation string) (*Page[generated.Activity], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListActivities"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Activity, *Response, error) {
		return s.ListActivities(ctx, path)
	})
}

// List returns cards.
func (s *CardsService) List(ctx context.Context, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = "/cards.json"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListCards"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Card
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
func (s *CardsService) ListPage(ctx context.Context, path string, continuation string) (*Page[generated.Card], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.List(ctx, path)
	})
}

// ListColumnCards returns cards.
func (s *CardsService) ListColumnCards(ctx context.Context, boardID string, columnID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListColumnCards", "/boards/%s/columns/%s/cards.json", boardID, columnID); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListColumnCards"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// ListColumnCardsPage reads one page of what ListColumnCards reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListColumnCards sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and boardID, columnID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListColumnCardsPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *CardsService) ListColumnCardsPage(ctx context.Context, boardID string, columnID string, path string, continuation string) (*Page[generated.Card], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListColumnCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.ListColumnCards(ctx, boardID, columnID, path)
	})
}

// MarkRead performs the MarkRead operation on a card.
func (s *CardsService) MarkRead(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("MarkCardRead", "/cards/%s/reading.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "MarkCardRead")), path, nil)
	return resp, err
}

// MarkUnread performs the MarkUnread operation on a card.
func (s *CardsService) MarkUnread(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("MarkCardUnread", "/cards/%s/reading.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "MarkCardUnread"), path)
}

// Move performs the Move operation on a card.
func (s *CardsService) Move(ctx context.Context, cardNumber string, req *generated.MoveCardRequest) (*generated.Card, *Response, error) {
	path, err := renderPath("MoveCard", "/cards/%s/board.json", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "MoveCard"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Pin performs the Pin operation on a card.
func (s *CardsService) Pin(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("PinCard", "/cards/%s/pin.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "PinCard")), path, nil)
	return resp, err
}

// Postpone performs the Postpone operation on a card.
func (s *CardsService) Postpone(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("PostponeCard", "/cards/%s/not_now.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "PostponeCard"), path, nil)
	return resp, err
}

// Publish performs the Publish operation on a card.
func (s *CardsService) Publish(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("PublishCard", "/cards/%s/publish.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "PublishCard"), path, nil)
	return resp, err
}

// Reopen performs the Reopen operation on a card.
func (s *CardsService) Reopen(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("ReopenCard", "/cards/%s/closure.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "ReopenCard"), path)
}

// SelfAssign performs the SelfAssign operation on a card.
func (s *CardsService) SelfAssign(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("SelfAssignCard", "/cards/%s/self_assignment.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "SelfAssignCard"), path, nil)
	return resp, err
}

// Tag performs the Tag operation on a card.
func (s *CardsService) Tag(ctx context.Context, cardNumber string, req *generated.TagCardRequest) (*Response, error) {
	path, err := renderPath("TagCard", "/cards/%s/taggings.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "TagCard"), path, req)
	return resp, err
}

// Triage performs the Triage operation on a card.
func (s *CardsService) Triage(ctx context.Context, cardNumber string, req *generated.TriageCardRequest) (*Response, error) {
	path, err := renderPath("TriageCard", "/cards/%s/triage.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "TriageCard"), path, req)
	return resp, err
}

// UnTriage performs the UnTriage operation on a card.
func (s *CardsService) UnTriage(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("UnTriageCard", "/cards/%s/triage.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(WithNoRetry(withOperation(ctx, "UnTriageCard")), path)
}

// Ungold performs the Ungold operation on a card.
func (s *CardsService) Ungold(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("UngoldCard", "/cards/%s/goldness.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "UngoldCard"), path)
}

// Unpin performs the Unpin operation on a card.
func (s *CardsService) Unpin(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("UnpinCard", "/cards/%s/pin.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(WithNoRetry(withOperation(ctx, "UnpinCard")), path)
}

// Unwatch performs the Unwatch operation on a card.
func (s *CardsService) Unwatch(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("UnwatchCard", "/cards/%s/watch.json", cardNumber)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "UnwatchCard"), path)
}

// Update updates a card.
func (s *CardsService) Update(ctx context.Context, cardNumber string, req *generated.UpdateCardRequest) (*generated.Card, *Response, error) {
	path, err := renderPath("UpdateCard", "/cards/%s", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateCard"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Watch performs the Watch operation on a card.
func (s *CardsService) Watch(ctx context.Context, cardNumber string) (*Response, error) {
	path, err := renderPath("WatchCard", "/cards/%s/watch.json", cardNumber)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "WatchCard")), path, nil)
	return resp, err
}
