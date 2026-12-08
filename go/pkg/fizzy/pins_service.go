// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// List returns pins.
func (s *PinsService) List(ctx context.Context) (_ []generated.Card, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListPins", OperationInfo{Service: "Pins", Operation: "List", ResourceType: "pins", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListPins"), "/my/pins.json")
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Card
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}
