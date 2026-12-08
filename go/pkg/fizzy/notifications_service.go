// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// BulkRead performs the BulkRead operation on a notification.
func (s *NotificationsService) BulkRead(ctx context.Context, req *generated.BulkReadNotificationsRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "BulkReadNotifications", OperationInfo{Service: "Notifications", Operation: "BulkRead", ResourceType: "read_notifications", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "BulkReadNotifications"), "/notifications/bulk_reading.json", req)
	return resp, err
}

// GetSettings returns settings.
func (s *NotificationsService) GetSettings(ctx context.Context) (_ *generated.NotificationSettings, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetNotificationSettings", OperationInfo{Service: "Notifications", Operation: "GetSettings", ResourceType: "notification_settings", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetNotificationSettings"), "/notifications/settings.json")
	if err != nil {
		return nil, nil, err
	}
	var result generated.NotificationSettings
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// GetTray returns a tray.
func (s *NotificationsService) GetTray(ctx context.Context, includeRead *bool) (_ []generated.Notification, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetNotificationTray", OperationInfo{Service: "Notifications", Operation: "GetTray", ResourceType: "notification_tray", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	path := "/notifications/tray.json"
	sep := "?"
	if includeRead != nil {
		path += fmt.Sprintf("%sinclude_read=%t", sep, *includeRead)
		sep = "&"
	}
	resp, err := s.client.Get(withOperation(ctx, "GetNotificationTray"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Notification
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// List returns notifications.
func (s *NotificationsService) List(ctx context.Context, path string) (_ []generated.Notification, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListNotifications", OperationInfo{Service: "Notifications", Operation: "List", ResourceType: "notifications", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.list(ctx, path)
}

// list is List without its operation hooks, for ListPage, which runs it
// inside its own operation.
func (s *NotificationsService) list(ctx context.Context, path string) ([]generated.Notification, *Response, error) {
	if path == "" {
		path = "/notifications.json"
	}
	resp, err := s.client.Get(withOperation(ctx, "ListNotifications"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Notification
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
func (s *NotificationsService) ListPage(ctx context.Context, path string, continuation string) (_ *Page[generated.Notification], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListNotifications", OperationInfo{Service: "Notifications", Operation: "List", ResourceType: "notifications", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListNotifications"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Notification, *Response, error) {
		return s.list(ctx, path)
	})
}

// Read performs the Read operation on a notification.
func (s *NotificationsService) Read(ctx context.Context, notificationID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ReadNotification", OperationInfo{Service: "Notifications", Operation: "Read", ResourceType: "notification", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "ReadNotification")), fmt.Sprintf("/notifications/%s/reading.json", notificationID), nil)
	return resp, err
}

// Unread performs the Unread operation on a notification.
func (s *NotificationsService) Unread(ctx context.Context, notificationID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UnreadNotification", OperationInfo{Service: "Notifications", Operation: "Unread", ResourceType: "notification", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "UnreadNotification"), fmt.Sprintf("/notifications/%s/reading.json", notificationID))
}

// UpdateSettings updates settings.
func (s *NotificationsService) UpdateSettings(ctx context.Context, req *generated.UpdateNotificationSettingsRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateNotificationSettings", OperationInfo{Service: "Notifications", Operation: "UpdateSettings", ResourceType: "notification_settings", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateNotificationSettings"), "/notifications/settings.json", req)
	return resp, err
}
