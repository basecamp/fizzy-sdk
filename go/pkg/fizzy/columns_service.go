// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates a column.
func (s *ColumnsService) Create(ctx context.Context, boardID string, req *generated.CreateColumnRequest) (*generated.Column, *Response, error) {
	path, err := renderPath("CreateColumn", "/boards/%s/columns.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreateColumn"), path, req)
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
	path, err := renderPath("DeleteColumn", "/boards/%s/columns/%s", boardID, columnID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteColumn"), path)
}

// Get returns a column.
func (s *ColumnsService) Get(ctx context.Context, boardID string, columnID string) (*generated.Column, *Response, error) {
	path, err := renderPath("GetColumn", "/boards/%s/columns/%s", boardID, columnID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetColumn"), path)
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
	path, err := renderPath("ListColumns", "/boards/%s/columns.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "ListColumns"), path)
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
	path, err := renderPath("MoveColumnLeft", "/columns/%s/left_position.json", columnID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "MoveColumnLeft"), path, nil)
	return resp, err
}

// MoveRight performs the MoveRight operation on a column.
func (s *ColumnsService) MoveRight(ctx context.Context, columnID string) (*Response, error) {
	path, err := renderPath("MoveColumnRight", "/columns/%s/right_position.json", columnID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "MoveColumnRight"), path, nil)
	return resp, err
}

// Update updates a column.
func (s *ColumnsService) Update(ctx context.Context, boardID string, columnID string, req *generated.UpdateColumnRequest) (*generated.Column, *Response, error) {
	path, err := renderPath("UpdateColumn", "/boards/%s/columns/%s", boardID, columnID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateColumn"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Column
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
