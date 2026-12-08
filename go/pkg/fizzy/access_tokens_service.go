// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Create creates an access token.
func (s *AccessTokensService) Create(ctx context.Context, req *generated.CreateAccessTokenRequest) (_ *generated.AccessToken, _ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "CreateAccessToken", OperationInfo{Service: "AccessTokens", Operation: "Create", ResourceType: "access_token", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateAccessToken"), "/my/access_tokens.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.AccessToken
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Delete deletes an access token.
func (s *AccessTokensService) Delete(ctx context.Context, accessTokenID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "DeleteAccessToken", OperationInfo{Service: "AccessTokens", Operation: "Delete", ResourceType: "access_token", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteAccessToken"), fmt.Sprintf("/my/access_tokens/%s", accessTokenID))
}

// List returns access tokens.
func (s *AccessTokensService) List(ctx context.Context) (_ []generated.AccessToken, _ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "ListAccessTokens", OperationInfo{Service: "AccessTokens", Operation: "List", ResourceType: "access_tokens", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListAccessTokens"), "/my/access_tokens.json")
	if err != nil {
		return nil, nil, err
	}
	var result []generated.AccessToken
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}
