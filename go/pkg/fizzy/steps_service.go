// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a step.
func (s *StepsService) Create(ctx context.Context, cardNumber string, req *generated.CreateStepRequest) (_ *generated.Step, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateStep", OperationInfo{Service: "Steps", Operation: "Create", ResourceType: "step", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateStep"), fmt.Sprintf("/cards/%s/steps.json", cardNumber), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Step
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a step.
func (s *StepsService) Delete(ctx context.Context, cardNumber string, stepID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteStep", OperationInfo{Service: "Steps", Operation: "Delete", ResourceType: "step", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteStep"), fmt.Sprintf("/cards/%s/steps/%s", cardNumber, stepID))
}

// Get returns a step.
func (s *StepsService) Get(ctx context.Context, cardNumber string, stepID string) (_ *generated.Step, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetStep", OperationInfo{Service: "Steps", Operation: "Get", ResourceType: "step", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetStep"), fmt.Sprintf("/cards/%s/steps/%s", cardNumber, stepID))
	if err != nil {
		return nil, nil, err
	}
	var result generated.Step
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// List returns steps.
func (s *StepsService) List(ctx context.Context, cardNumber string) (_ []generated.Step, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListSteps", OperationInfo{Service: "Steps", Operation: "List", ResourceType: "steps", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListSteps"), fmt.Sprintf("/cards/%s/steps.json", cardNumber))
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Step
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// Update updates a step.
func (s *StepsService) Update(ctx context.Context, cardNumber string, stepID string, req *generated.UpdateStepRequest) (_ *generated.Step, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateStep", OperationInfo{Service: "Steps", Operation: "Update", ResourceType: "step", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateStep"), fmt.Sprintf("/cards/%s/steps/%s", cardNumber, stepID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Step
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
