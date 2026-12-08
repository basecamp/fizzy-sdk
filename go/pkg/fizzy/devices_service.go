// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Register performs the Register operation on a device.
func (s *DevicesService) Register(ctx context.Context, accountID string, req *generated.RegisterDeviceRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "RegisterDevice", OperationInfo{Service: "Devices", Operation: "Register", ResourceType: "device", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "RegisterDevice"), fmt.Sprintf("/%s/devices", accountID), req)
	return resp, err
}

// Unregister performs the Unregister operation on a device.
func (s *DevicesService) Unregister(ctx context.Context, accountID string, deviceToken string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "UnregisterDevice", OperationInfo{Service: "Devices", Operation: "Unregister", ResourceType: "device", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "UnregisterDevice"), fmt.Sprintf("/%s/devices/%s", accountID, deviceToken))
}
