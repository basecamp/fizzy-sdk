// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Register performs the Register operation on a device.
func (s *DevicesService) Register(ctx context.Context, accountID string, req *generated.RegisterDeviceRequest) (*Response, error) {
	path, err := renderPath("RegisterDevice", "/%s/devices", accountID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "RegisterDevice"), path, req)
	return resp, err
}

// Unregister performs the Unregister operation on a device.
func (s *DevicesService) Unregister(ctx context.Context, accountID string, deviceToken string) (*Response, error) {
	path, err := renderPath("UnregisterDevice", "/%s/devices/%s", accountID, deviceToken)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "UnregisterDevice"), path)
}
