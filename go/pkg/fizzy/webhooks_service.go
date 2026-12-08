// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Activate performs the Activate operation on a webhook.
func (s *WebhooksService) Activate(ctx context.Context, boardID string, webhookID string) (*Response, error) {
	path, err := renderPath("ActivateWebhook", "/boards/%s/webhooks/%s/activation.json", boardID, webhookID)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Post(WithIdempotent(withOperation(ctx, "ActivateWebhook")), path, nil)
	return resp, err
}

// Create creates a webhook.
func (s *WebhooksService) Create(ctx context.Context, boardID string, req *generated.CreateWebhookRequest) (*generated.Webhook, *Response, error) {
	path, err := renderPath("CreateWebhook", "/boards/%s/webhooks.json", boardID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Post(withOperation(ctx, "CreateWebhook"), path, req)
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
func (s *WebhooksService) Delete(ctx context.Context, boardID string, webhookID string) (*Response, error) {
	path, err := renderPath("DeleteWebhook", "/boards/%s/webhooks/%s", boardID, webhookID)
	if err != nil {
		return nil, err
	}
	return s.client.Delete(withOperation(ctx, "DeleteWebhook"), path)
}

// Get returns a webhook.
func (s *WebhooksService) Get(ctx context.Context, boardID string, webhookID string) (*generated.Webhook, *Response, error) {
	path, err := renderPath("GetWebhook", "/boards/%s/webhooks/%s", boardID, webhookID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Get(withOperation(ctx, "GetWebhook"), path)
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
func (s *WebhooksService) ListWebhookDeliveries(ctx context.Context, boardID string, webhookID string, path string) ([]generated.WebhookDelivery, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListWebhookDeliveries", "/boards/%s/webhooks/%s/deliveries.json", boardID, webhookID); err != nil {
			return nil, nil, err
		}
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
func (s *WebhooksService) ListWebhookDeliveriesPage(ctx context.Context, boardID string, webhookID string, path string, continuation string) (*Page[generated.WebhookDelivery], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListWebhookDeliveries"), s.client.parent, continuation, func(ctx context.Context) ([]generated.WebhookDelivery, *Response, error) {
		return s.ListWebhookDeliveries(ctx, boardID, webhookID, path)
	})
}

// List returns webhooks.
func (s *WebhooksService) List(ctx context.Context, boardID string, path string) ([]generated.Webhook, *Response, error) {
	if path == "" {
		var err error
		if path, err = renderPath("ListWebhooks", "/boards/%s/webhooks.json", boardID); err != nil {
			return nil, nil, err
		}
	}
	resp, err := s.client.Get(withOperation(ctx, "ListWebhooks"), path)
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Webhook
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
// the first page's request, built from this call's account and boardID and path (query aside):
// a continuation whose path is not the one these arguments build (another
// list, operation or account) is refused. ListPage fails either way with a
// usage error before any request.
// path must be an API path, not an absolute URL, continuation or not: a URL
// is read only as a continuation, whose origin and path are checked.
func (s *WebhooksService) ListPage(ctx context.Context, boardID string, path string, continuation string) (*Page[generated.Webhook], error) {
	if err := checkPagePath(path); err != nil {
		return nil, err
	}
	return readPage(withOperation(ctx, "ListWebhooks"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Webhook, *Response, error) {
		return s.List(ctx, boardID, path)
	})
}

// Update updates a webhook.
func (s *WebhooksService) Update(ctx context.Context, boardID string, webhookID string, req *generated.UpdateWebhookRequest) (*generated.Webhook, *Response, error) {
	path, err := renderPath("UpdateWebhook", "/boards/%s/webhooks/%s", boardID, webhookID)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.client.Patch(withOperation(ctx, "UpdateWebhook"), path, req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Webhook
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
