// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// ConfirmEmailAddressChange performs the ConfirmEmailAddressChange operation on a user.
func (s *UsersService) ConfirmEmailAddressChange(ctx context.Context, userID string, emailAddressToken string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ConfirmEmailAddressChange", OperationInfo{Service: "Users", Operation: "ConfirmEmailAddressChange", ResourceType: "confirmemailaddresschange", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "ConfirmEmailAddressChange"), fmt.Sprintf("/users/%s/email_addresses/%s/confirmation.json", userID, emailAddressToken), nil)
	return resp, err
}

// CreatePushSubscription creates a push subscription.
func (s *UsersService) CreatePushSubscription(ctx context.Context, userID string, req *generated.CreatePushSubscriptionRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreatePushSubscription", OperationInfo{Service: "Users", Operation: "CreatePushSubscription", ResourceType: "push_subscription", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreatePushSubscription"), fmt.Sprintf("/users/%s/push_subscriptions.json", userID), req)
	return resp, err
}

// CreateUserDataExport creates a user data export.
func (s *UsersService) CreateUserDataExport(ctx context.Context, userID string) (_ *generated.DataExport, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateUserDataExport", OperationInfo{Service: "Users", Operation: "CreateUserDataExport", ResourceType: "user_data_export", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateUserDataExport"), fmt.Sprintf("/users/%s/data_exports.json", userID), nil)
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
func (s *UsersService) Deactivate(ctx context.Context, userID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeactivateUser", OperationInfo{Service: "Users", Operation: "Deactivate", ResourceType: "user", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeactivateUser"), fmt.Sprintf("/users/%s", userID))
}

// DeletePushSubscription deletes a push subscription.
func (s *UsersService) DeletePushSubscription(ctx context.Context, userID string, pushSubscriptionID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeletePushSubscription", OperationInfo{Service: "Users", Operation: "DeletePushSubscription", ResourceType: "push_subscription", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeletePushSubscription"), fmt.Sprintf("/users/%s/push_subscriptions/%s", userID, pushSubscriptionID))
}

// DeleteAvatar deletes an avatar.
func (s *UsersService) DeleteAvatar(ctx context.Context, userID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteUserAvatar", OperationInfo{Service: "Users", Operation: "DeleteAvatar", ResourceType: "user_avatar", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteUserAvatar"), fmt.Sprintf("/users/%s/avatar", userID))
}

// Get returns a user.
func (s *UsersService) Get(ctx context.Context, userID string) (_ *generated.User, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetUser", OperationInfo{Service: "Users", Operation: "Get", ResourceType: "user", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetUser"), fmt.Sprintf("/users/%s", userID))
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
func (s *UsersService) GetUserDataExport(ctx context.Context, userID string, exportID string) (_ *generated.DataExport, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetUserDataExport", OperationInfo{Service: "Users", Operation: "GetUserDataExport", ResourceType: "user_data_export", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetUserDataExport"), fmt.Sprintf("/users/%s/data_exports/%s", userID, exportID))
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
func (s *UsersService) List(ctx context.Context, path string) (_ []generated.User, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListUsers", OperationInfo{Service: "Users", Operation: "List", ResourceType: "users", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *UsersService) list(ctx context.Context, path string) ([]generated.User, *Response, error) {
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
func (s *UsersService) ListPage(ctx context.Context, path string, continuation string) (_ *Page[generated.User], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListUsers", OperationInfo{Service: "Users", Operation: "List", ResourceType: "users", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListUsers"), s.client.parent, continuation, func(ctx context.Context) ([]generated.User, *Response, error) {
		return s.list(ctx, path)
	})
}

// RequestEmailAddressChange performs the RequestEmailAddressChange operation on a user.
func (s *UsersService) RequestEmailAddressChange(ctx context.Context, userID string, req *generated.RequestEmailAddressChangeRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "RequestEmailAddressChange", OperationInfo{Service: "Users", Operation: "RequestEmailAddressChange", ResourceType: "requestemailaddresschange", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "RequestEmailAddressChange"), fmt.Sprintf("/users/%s/email_addresses.json", userID), req)
	return resp, err
}

// Update updates a user.
func (s *UsersService) Update(ctx context.Context, userID string, req *generated.UpdateUserRequest) (_ *generated.User, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateUser", OperationInfo{Service: "Users", Operation: "Update", ResourceType: "user", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateUser"), fmt.Sprintf("/users/%s", userID), req)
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
func (s *UsersService) UpdateRole(ctx context.Context, userID string, req *generated.UpdateUserRoleRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateUserRole", OperationInfo{Service: "Users", Operation: "UpdateRole", ResourceType: "user_role", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateUserRole"), fmt.Sprintf("/users/%s/role.json", userID), req)
	return resp, err
}
