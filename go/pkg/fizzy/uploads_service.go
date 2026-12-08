// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// CreateDirectUpload creates an upload.
func (s *UploadsService) CreateDirectUpload(ctx context.Context, req *generated.CreateDirectUploadRequest) (_ *generated.DirectUpload, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateDirectUpload", OperationInfo{Service: "Uploads", Operation: "CreateDirectUpload", ResourceType: "direct_upload", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateDirectUpload"), "/rails/active_storage/direct_uploads", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.DirectUpload
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
