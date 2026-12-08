// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// CompleteJoin performs the CompleteJoin operation on a session.
func (s *SessionsService) CompleteJoin(ctx context.Context, req *generated.CompleteJoinRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "CompleteJoin", OperationInfo{Service: "Sessions", Operation: "CompleteJoin", ResourceType: "join", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CompleteJoin"), "/users/joins.json", req)
	return resp, err
}

// CompleteSignup performs the CompleteSignup operation on a session.
func (s *SessionsService) CompleteSignup(ctx context.Context, req *generated.CompleteSignupRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "CompleteSignup", OperationInfo{Service: "Sessions", Operation: "CompleteSignup", ResourceType: "signup", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CompleteSignup"), "/signup/completion.json", req)
	return resp, err
}

// Create creates a session.
func (s *SessionsService) Create(ctx context.Context, req *generated.CreateSessionRequest) (_ *generated.PendingAuthentication, _ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "CreateSession", OperationInfo{Service: "Sessions", Operation: "Create", ResourceType: "session", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateSession"), "/session.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.PendingAuthentication
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// Destroy performs the Destroy operation on a session.
func (s *SessionsService) Destroy(ctx context.Context) (_ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "DestroySession", OperationInfo{Service: "Sessions", Operation: "Destroy", ResourceType: "session", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(WithNoRetry(withOperation(ctx, "DestroySession")), "/session.json")
}

// RedeemMagicLink performs the RedeemMagicLink operation on a session.
func (s *SessionsService) RedeemMagicLink(ctx context.Context, req *generated.RedeemMagicLinkRequest) (_ *generated.SessionAuthorization, _ *Response, err error) {
	ctx, endOperation, err := s.client.startOperation(ctx, "RedeemMagicLink", OperationInfo{Service: "Sessions", Operation: "RedeemMagicLink", ResourceType: "magic_link", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "RedeemMagicLink"), "/session/magic_link.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.SessionAuthorization
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}
