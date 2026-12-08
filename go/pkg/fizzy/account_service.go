// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// CreateExport creates an export.
func (s *AccountService) CreateExport(ctx context.Context) (_ *generated.AccountExport, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateAccountExport", OperationInfo{Service: "Account", Operation: "CreateExport", ResourceType: "account_export", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateAccountExport"), "/account/exports.json", nil)
	if err != nil {
		return nil, nil, err
	}
	var result generated.AccountExport
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// GetExport returns an export.
func (s *AccountService) GetExport(ctx context.Context, exportID string) (_ *generated.AccountExport, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetAccountExport", OperationInfo{Service: "Account", Operation: "GetExport", ResourceType: "account_export", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetAccountExport"), fmt.Sprintf("/account/exports/%s", exportID))
	if err != nil {
		return nil, nil, err
	}
	var result generated.AccountExport
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// GetSettings returns settings.
func (s *AccountService) GetSettings(ctx context.Context) (_ *generated.AccountSettings, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetAccountSettings", OperationInfo{Service: "Account", Operation: "GetSettings", ResourceType: "account_settings", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetAccountSettings"), "/account/settings.json")
	if err != nil {
		return nil, nil, err
	}
	var result generated.AccountSettings
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// GetJoinCode returns a join code.
func (s *AccountService) GetJoinCode(ctx context.Context) (_ *generated.JoinCode, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "GetJoinCode", OperationInfo{Service: "Account", Operation: "GetJoinCode", ResourceType: "join_code", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "GetJoinCode"), "/account/join_code.json")
	if err != nil {
		return nil, nil, err
	}
	var result generated.JoinCode
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// ResetJoinCode performs the ResetJoinCode operation on an account.
func (s *AccountService) ResetJoinCode(ctx context.Context) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ResetJoinCode", OperationInfo{Service: "Account", Operation: "ResetJoinCode", ResourceType: "resetjoincode", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(WithNoRetry(withOperation(ctx, "ResetJoinCode")), "/account/join_code.json")
}

// UpdateEntropy updates an entropy.
func (s *AccountService) UpdateEntropy(ctx context.Context, req *generated.UpdateAccountEntropyRequest) (_ *generated.AccountSettings, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateAccountEntropy", OperationInfo{Service: "Account", Operation: "UpdateEntropy", ResourceType: "account_entropy", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Put(withOperation(ctx, "UpdateAccountEntropy"), "/account/entropy.json", req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.AccountSettings
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// UpdateSettings updates settings.
func (s *AccountService) UpdateSettings(ctx context.Context, req *generated.UpdateAccountSettingsRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateAccountSettings", OperationInfo{Service: "Account", Operation: "UpdateSettings", ResourceType: "account_settings", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateAccountSettings"), "/account/settings.json", req)
	return resp, err
}

// UpdateJoinCode updates a join code.
func (s *AccountService) UpdateJoinCode(ctx context.Context, req *generated.UpdateJoinCodeRequest) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "UpdateJoinCode", OperationInfo{Service: "Account", Operation: "UpdateJoinCode", ResourceType: "join_code", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Patch(withOperation(ctx, "UpdateJoinCode"), "/account/join_code.json", req)
	return resp, err
}
