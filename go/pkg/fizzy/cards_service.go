// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Assign performs the Assign operation on a card.
func (s *CardsService) Assign(ctx context.Context, cardNumber string, req *generated.AssignCardRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "AssignCard", OperationInfo{Service: "Cards", Operation: "Assign", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "AssignCard"), fmt.Sprintf("/cards/%s/assignments.json", cardNumber), req)
	return resp, err
}

// Close performs the Close operation on a card.
func (s *CardsService) Close(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CloseCard", OperationInfo{Service: "Cards", Operation: "Close", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "CloseCard")), fmt.Sprintf("/cards/%s/closure.json", cardNumber), nil)
	return resp, err
}

// Create creates a card.
func (s *CardsService) Create(ctx context.Context, req *generated.CreateCardRequest) (_ *generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateCard", OperationInfo{Service: "Cards", Operation: "Create", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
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
func (s *CardsService) Delete(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteCard", OperationInfo{Service: "Cards", Operation: "Delete", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteCard"), fmt.Sprintf("/cards/%s", cardNumber))
}

// DeleteImage deletes an image.
func (s *CardsService) DeleteImage(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteCardImage", OperationInfo{Service: "Cards", Operation: "DeleteImage", ResourceType: "card_image", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteCardImage"), fmt.Sprintf("/cards/%s/image.json", cardNumber))
}

// Get returns a card.
func (s *CardsService) Get(ctx context.Context, cardNumber string) (_ *generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetCard", OperationInfo{Service: "Cards", Operation: "Get", ResourceType: "card", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetCard"), fmt.Sprintf("/cards/%s", cardNumber))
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
func (s *CardsService) Gold(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GoldCard", OperationInfo{Service: "Cards", Operation: "Gold", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "GoldCard")), fmt.Sprintf("/cards/%s/goldness.json", cardNumber), nil)
	return resp, err
}

// ListActivities returns activities.
func (s *CardsService) ListActivities(ctx context.Context, path string) (_ []generated.Activity, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListActivities", OperationInfo{Service: "Cards", Operation: "ListActivities", ResourceType: "activities", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listActivities(ctx, path)
}

// listActivities is ListActivities without its operation hooks, for ListActivitiesPage, which runs it
// inside its own operation.
func (s *CardsService) listActivities(ctx context.Context, path string) ([]generated.Activity, *Response, error) {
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
func (s *CardsService) ListActivitiesPage(ctx context.Context, path string, continuation string) (_ *Page[generated.Activity], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListActivities", OperationInfo{Service: "Cards", Operation: "ListActivities", ResourceType: "activities", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListActivities"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Activity, *Response, error) {
		return s.listActivities(ctx, path)
	})
}

// List returns cards.
func (s *CardsService) List(ctx context.Context, path string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListCards", OperationInfo{Service: "Cards", Operation: "List", ResourceType: "cards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *CardsService) list(ctx context.Context, path string) ([]generated.Card, *Response, error) {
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
func (s *CardsService) ListPage(ctx context.Context, path string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListCards", OperationInfo{Service: "Cards", Operation: "List", ResourceType: "cards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.list(ctx, path)
	})
}

// ListColumnCards returns cards.
func (s *CardsService) ListColumnCards(ctx context.Context, boardID string, columnID string, path string) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListColumnCards", OperationInfo{Service: "Cards", Operation: "ListColumnCards", ResourceType: "column_cards", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listColumnCards(ctx, boardID, columnID, path)
}

// listColumnCards is ListColumnCards without its operation hooks, for ListColumnCardsPage, which runs it
// inside its own operation.
func (s *CardsService) listColumnCards(ctx context.Context, boardID string, columnID string, path string) ([]generated.Card, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/columns/%s/cards.json", boardID, columnID)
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
func (s *CardsService) ListColumnCardsPage(ctx context.Context, boardID string, columnID string, path string, continuation string) (_ *Page[generated.Card], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListColumnCards", OperationInfo{Service: "Cards", Operation: "ListColumnCards", ResourceType: "column_cards", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListColumnCards"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Card, *Response, error) {
		return s.listColumnCards(ctx, boardID, columnID, path)
	})
}

// MarkRead performs the MarkRead operation on a card.
func (s *CardsService) MarkRead(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "MarkCardRead", OperationInfo{Service: "Cards", Operation: "MarkRead", ResourceType: "markcardread", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "MarkCardRead")), fmt.Sprintf("/cards/%s/reading.json", cardNumber), nil)
	return resp, err
}

// MarkUnread performs the MarkUnread operation on a card.
func (s *CardsService) MarkUnread(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "MarkCardUnread", OperationInfo{Service: "Cards", Operation: "MarkUnread", ResourceType: "markcardunread", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "MarkCardUnread"), fmt.Sprintf("/cards/%s/reading.json", cardNumber))
}

// Move performs the Move operation on a card.
func (s *CardsService) Move(ctx context.Context, cardNumber string, req *generated.MoveCardRequest) (_ *generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "MoveCard", OperationInfo{Service: "Cards", Operation: "Move", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "MoveCard"), fmt.Sprintf("/cards/%s/board.json", cardNumber), req)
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
func (s *CardsService) Pin(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "PinCard", OperationInfo{Service: "Cards", Operation: "Pin", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "PinCard")), fmt.Sprintf("/cards/%s/pin.json", cardNumber), nil)
	return resp, err
}

// Postpone performs the Postpone operation on a card.
func (s *CardsService) Postpone(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "PostponeCard", OperationInfo{Service: "Cards", Operation: "Postpone", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "PostponeCard"), fmt.Sprintf("/cards/%s/not_now.json", cardNumber), nil)
	return resp, err
}

// Publish performs the Publish operation on a card.
func (s *CardsService) Publish(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "PublishCard", OperationInfo{Service: "Cards", Operation: "Publish", ResourceType: "publishcard", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "PublishCard"), fmt.Sprintf("/cards/%s/publish.json", cardNumber), nil)
	return resp, err
}

// Reopen performs the Reopen operation on a card.
func (s *CardsService) Reopen(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ReopenCard", OperationInfo{Service: "Cards", Operation: "Reopen", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "ReopenCard"), fmt.Sprintf("/cards/%s/closure.json", cardNumber))
}

// SelfAssign performs the SelfAssign operation on a card.
func (s *CardsService) SelfAssign(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "SelfAssignCard", OperationInfo{Service: "Cards", Operation: "SelfAssign", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "SelfAssignCard"), fmt.Sprintf("/cards/%s/self_assignment.json", cardNumber), nil)
	return resp, err
}

// Tag performs the Tag operation on a card.
func (s *CardsService) Tag(ctx context.Context, cardNumber string, req *generated.TagCardRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "TagCard", OperationInfo{Service: "Cards", Operation: "Tag", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "TagCard"), fmt.Sprintf("/cards/%s/taggings.json", cardNumber), req)
	return resp, err
}

// Triage performs the Triage operation on a card.
func (s *CardsService) Triage(ctx context.Context, cardNumber string, req *generated.TriageCardRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "TriageCard", OperationInfo{Service: "Cards", Operation: "Triage", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "TriageCard"), fmt.Sprintf("/cards/%s/triage.json", cardNumber), req)
	return resp, err
}

// UnTriage performs the UnTriage operation on a card.
func (s *CardsService) UnTriage(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UnTriageCard", OperationInfo{Service: "Cards", Operation: "UnTriage", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(WithNoRetry(withOperation(ctx, "UnTriageCard")), fmt.Sprintf("/cards/%s/triage.json", cardNumber))
}

// Ungold performs the Ungold operation on a card.
func (s *CardsService) Ungold(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UngoldCard", OperationInfo{Service: "Cards", Operation: "Ungold", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "UngoldCard"), fmt.Sprintf("/cards/%s/goldness.json", cardNumber))
}

// Unpin performs the Unpin operation on a card.
func (s *CardsService) Unpin(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UnpinCard", OperationInfo{Service: "Cards", Operation: "Unpin", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(WithNoRetry(withOperation(ctx, "UnpinCard")), fmt.Sprintf("/cards/%s/pin.json", cardNumber))
}

// Unwatch performs the Unwatch operation on a card.
func (s *CardsService) Unwatch(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UnwatchCard", OperationInfo{Service: "Cards", Operation: "Unwatch", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "UnwatchCard"), fmt.Sprintf("/cards/%s/watch.json", cardNumber))
}

// Update updates a card.
func (s *CardsService) Update(ctx context.Context, cardNumber string, req *generated.UpdateCardRequest) (_ *generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateCard", OperationInfo{Service: "Cards", Operation: "Update", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateCard"), fmt.Sprintf("/cards/%s", cardNumber), req)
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
func (s *CardsService) Watch(ctx context.Context, cardNumber string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "WatchCard", OperationInfo{Service: "Cards", Operation: "Watch", ResourceType: "card", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "WatchCard")), fmt.Sprintf("/cards/%s/watch.json", cardNumber), nil)
	return resp, err
}
