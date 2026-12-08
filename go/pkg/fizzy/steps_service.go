// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a step.
func (s *StepsService) Create(ctx context.Context, cardNumber string, req *generated.CreateStepRequest) (*generated.Step, *Response, error) {
	path, err := renderPath("CreateStep", "/cards/%s/steps.json", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreateStep"), path, req)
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
func (s *StepsService) Delete(ctx context.Context, cardNumber string, stepID string) (*Response, error) {
	path, err := renderPath("DeleteStep", "/cards/%s/steps/%s", cardNumber, stepID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteStep"), path)
}

// Get returns a step.
func (s *StepsService) Get(ctx context.Context, cardNumber string, stepID string) (*generated.Step, *Response, error) {
	path, err := renderPath("GetStep", "/cards/%s/steps/%s", cardNumber, stepID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetStep"), path)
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
func (s *StepsService) List(ctx context.Context, cardNumber string) ([]generated.Step, *Response, error) {
	path, err := renderPath("ListSteps", "/cards/%s/steps.json", cardNumber)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "ListSteps"), path)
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
func (s *StepsService) Update(ctx context.Context, cardNumber string, stepID string, req *generated.UpdateStepRequest) (*generated.Step, *Response, error) {
	path, err := renderPath("UpdateStep", "/cards/%s/steps/%s", cardNumber, stepID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateStep"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Step
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
