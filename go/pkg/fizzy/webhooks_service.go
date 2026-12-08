// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Activate performs the Activate operation on a webhook.
func (s *WebhooksService) Activate(ctx context.Context, boardID string, webhookID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ActivateWebhook", OperationInfo{Service: "Webhooks", Operation: "Activate", ResourceType: "webhook", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "ActivateWebhook")), fmt.Sprintf("/boards/%s/webhooks/%s/activation.json", boardID, webhookID), nil)
	return resp, err
}

// Create creates a webhook.
func (s *WebhooksService) Create(ctx context.Context, boardID string, req *generated.CreateWebhookRequest) (_ *generated.Webhook, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateWebhook", OperationInfo{Service: "Webhooks", Operation: "Create", ResourceType: "webhook", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateWebhook"), fmt.Sprintf("/boards/%s/webhooks.json", boardID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Webhook
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes a webhook.
func (s *WebhooksService) Delete(ctx context.Context, boardID string, webhookID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteWebhook", OperationInfo{Service: "Webhooks", Operation: "Delete", ResourceType: "webhook", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteWebhook"), fmt.Sprintf("/boards/%s/webhooks/%s", boardID, webhookID))
}

// Get returns a webhook.
func (s *WebhooksService) Get(ctx context.Context, boardID string, webhookID string) (_ *generated.Webhook, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetWebhook", OperationInfo{Service: "Webhooks", Operation: "Get", ResourceType: "webhook", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetWebhook"), fmt.Sprintf("/boards/%s/webhooks/%s", boardID, webhookID))
	if err != nil {
		return nil, nil, err
	}
	var result generated.Webhook
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// ListWebhookDeliveries returns webhook deliveries.
func (s *WebhooksService) ListWebhookDeliveries(ctx context.Context, boardID string, webhookID string, path string) (_ []generated.WebhookDelivery, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListWebhookDeliveries", OperationInfo{Service: "Webhooks", Operation: "ListWebhookDeliveries", ResourceType: "webhook_deliveries", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	return s.listWebhookDeliveries(ctx, boardID, webhookID, path)
}

// listWebhookDeliveries is ListWebhookDeliveries without its operation hooks, for ListWebhookDeliveriesPage, which runs it
// inside its own operation.
func (s *WebhooksService) listWebhookDeliveries(ctx context.Context, boardID string, webhookID string, path string) ([]generated.WebhookDelivery, *Response, error) {
	if path == "" {
		path = fmt.Sprintf("/boards/%s/webhooks/%s/deliveries.json", boardID, webhookID)
	}
	resp, err := s.client.Get(withOperation(ctx, "ListWebhookDeliveries"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.WebhookDelivery
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// ListWebhookDeliveriesPage reads one page of what ListWebhookDeliveries reads: exactly one request, that page's
// items, and a continuation for the page after it (README, "Single-page
// reads"). An empty continuation means the first page: the request
// ListWebhookDeliveries sends. A non-empty continuation, a previous Page.Next, is fetched
// verbatim, its own query standing in for any filters. It must be an
// absolute URL on the client's base-URL origin whose path is the path of
// the first page's request, built from this call's account and boardID, webhookID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListWebhookDeliveriesPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *WebhooksService) ListWebhookDeliveriesPage(ctx context.Context, boardID string, webhookID string, path string, continuation string) (_ *Page[generated.WebhookDelivery], err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListWebhookDeliveries", OperationInfo{Service: "Webhooks", Operation: "ListWebhookDeliveries", ResourceType: "webhook_deliveries", IsMutation: false})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListWebhookDeliveries"), s.client.parent, continuation, func(ctx context.Context) ([]generated.WebhookDelivery, *Response, error) {
		return s.listWebhookDeliveries(ctx, boardID, webhookID, path)
	})
}

// List returns webhooks.
func (s *WebhooksService) List(ctx context.Context, boardID string) (_ []generated.Webhook, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListWebhooks", OperationInfo{Service: "Webhooks", Operation: "List", ResourceType: "webhooks", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListWebhooks"), fmt.Sprintf("/boards/%s/webhooks.json", boardID))
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Webhook
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// Update updates a webhook.
func (s *WebhooksService) Update(ctx context.Context, boardID string, webhookID string, req *generated.UpdateWebhookRequest) (_ *generated.Webhook, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateWebhook", OperationInfo{Service: "Webhooks", Operation: "Update", ResourceType: "webhook", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateWebhook"), fmt.Sprintf("/boards/%s/webhooks/%s", boardID, webhookID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Webhook
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
