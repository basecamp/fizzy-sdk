// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a column.
func (s *ColumnsService) Create(ctx context.Context, boardID string, req *generated.CreateColumnRequest) (*generated.Column, *Response, error) {
	resp, err := s.client.Post(withOperation(ctx, "CreateColumn"), fmt.Sprintf("/boards/%s/columns.json", boardID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Column
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a column.
func (s *ColumnsService) Delete(ctx context.Context, boardID string, columnID string) (*Response, error) {
	return s.client.Delete(withOperation(ctx, "DeleteColumn"), fmt.Sprintf("/boards/%s/columns/%s", boardID, columnID))
}

// Get returns a column.
func (s *ColumnsService) Get(ctx context.Context, boardID string, columnID string) (*generated.Column, *Response, error) {
	resp, err := s.client.Get(withOperation(ctx, "GetColumn"), fmt.Sprintf("/boards/%s/columns/%s", boardID, columnID))
	if err != nil {
		return nil, nil, err
	}
	var result generated.Column
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// List returns columns.
func (s *ColumnsService) List(ctx context.Context, boardID string) ([]generated.Column, *Response, error) {
	resp, err := s.client.Get(withOperation(ctx, "ListColumns"), fmt.Sprintf("/boards/%s/columns.json", boardID))
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Column
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// MoveLeft performs the MoveLeft operation on a column.
func (s *ColumnsService) MoveLeft(ctx context.Context, columnID string) (*Response, error) {
	resp, err := s.client.Post(withOperation(ctx, "MoveColumnLeft"), fmt.Sprintf("/columns/%s/left_position.json", columnID), nil)
	return resp, err
}

// MoveRight performs the MoveRight operation on a column.
func (s *ColumnsService) MoveRight(ctx context.Context, columnID string) (*Response, error) {
	resp, err := s.client.Post(withOperation(ctx, "MoveColumnRight"), fmt.Sprintf("/columns/%s/right_position.json", columnID), nil)
	return resp, err
}

// Update updates a column.
func (s *ColumnsService) Update(ctx context.Context, boardID string, columnID string, req *generated.UpdateColumnRequest) (*generated.Column, *Response, error) {
	resp, err := s.client.Patch(withOperation(ctx, "UpdateColumn"), fmt.Sprintf("/boards/%s/columns/%s", boardID, columnID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Column
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
