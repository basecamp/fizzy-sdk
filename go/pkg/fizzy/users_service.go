// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// ConfirmEmailAddressChange performs the ConfirmEmailAddressChange operation on a user.
func (s *UsersService) ConfirmEmailAddressChange(ctx context.Context, userID string, emailAddressToken string) (*Response, error) {
	path, err := renderPath("ConfirmEmailAddressChange", "/users/%s/email_addresses/%s/confirmation.json", userID, emailAddressToken)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "ConfirmEmailAddressChange"), path, nil)
	return resp, err
}

// CreatePushSubscription creates a push subscription.
func (s *UsersService) CreatePushSubscription(ctx context.Context, userID string, req *generated.CreatePushSubscriptionRequest) (*Response, error) {
	path, err := renderPath("CreatePushSubscription", "/users/%s/push_subscriptions.json", userID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreatePushSubscription"), path, req)
	return resp, err
}

// CreateUserDataExport creates a user data export.
func (s *UsersService) CreateUserDataExport(ctx context.Context, userID string) (*generated.DataExport, *Response, error) {
	path, err := renderPath("CreateUserDataExport", "/users/%s/data_exports.json", userID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreateUserDataExport"), path, nil)
	if err != nil {
		return nil, nil, err
	}
	var result generated.DataExport
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Deactivate performs the Deactivate operation on a user.
func (s *UsersService) Deactivate(ctx context.Context, userID string) (*Response, error) {
	path, err := renderPath("DeactivateUser", "/users/%s", userID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeactivateUser"), path)
}

// DeletePushSubscription deletes a push subscription.
func (s *UsersService) DeletePushSubscription(ctx context.Context, userID string, pushSubscriptionID string) (*Response, error) {
	path, err := renderPath("DeletePushSubscription", "/users/%s/push_subscriptions/%s", userID, pushSubscriptionID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeletePushSubscription"), path)
}

// DeleteAvatar deletes an avatar.
func (s *UsersService) DeleteAvatar(ctx context.Context, userID string) (*Response, error) {
	path, err := renderPath("DeleteUserAvatar", "/users/%s/avatar", userID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteUserAvatar"), path)
}

// Get returns a user.
func (s *UsersService) Get(ctx context.Context, userID string) (*generated.User, *Response, error) {
	path, err := renderPath("GetUser", "/users/%s", userID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetUser"), path)
	if err != nil {
		return nil, nil, err
	}
	var result generated.User
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// GetUserDataExport returns a user data export.
func (s *UsersService) GetUserDataExport(ctx context.Context, userID string, exportID string) (*generated.DataExport, *Response, error) {
	path, err := renderPath("GetUserDataExport", "/users/%s/data_exports/%s", userID, exportID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetUserDataExport"), path)
	if err != nil {
		return nil, nil, err
	}
	var result generated.DataExport
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// List returns users.
func (s *UsersService) List(ctx context.Context, path string) ([]generated.User, *Response, error) {
	if path == "" {
		path = "/users.json"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListUsers"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.User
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
func (s *UsersService) ListPage(ctx context.Context, path string, continuation string) (*Page[generated.User], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListUsers"), s.client.parent, continuation, func(ctx context.Context) ([]generated.User, *Response, error) {
		return s.List(ctx, path)
	})
}

// RequestEmailAddressChange performs the RequestEmailAddressChange operation on a user.
func (s *UsersService) RequestEmailAddressChange(ctx context.Context, userID string, req *generated.RequestEmailAddressChangeRequest) (*Response, error) {
	path, err := renderPath("RequestEmailAddressChange", "/users/%s/email_addresses.json", userID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "RequestEmailAddressChange"), path, req)
	return resp, err
}

// Update updates a user.
func (s *UsersService) Update(ctx context.Context, userID string, req *generated.UpdateUserRequest) (*generated.User, *Response, error) {
	path, err := renderPath("UpdateUser", "/users/%s", userID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateUser"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.User
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// UpdateRole updates a role.
func (s *UsersService) UpdateRole(ctx context.Context, userID string, req *generated.UpdateUserRoleRequest) (*Response, error) {
	path, err := renderPath("UpdateUserRole", "/users/%s/role.json", userID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateUserRole"), path, req)
	return resp, err
}
