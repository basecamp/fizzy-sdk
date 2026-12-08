// Code generated from openapi.json — DO NOT EDIT.
package fizzy

import (
	"context"
	"fmt"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// CreateCard creates a reaction.
func (s *ReactionsService) CreateCard(ctx context.Context, cardNumber string, req *generated.CreateCardReactionRequest) (_ *generated.Reaction, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateCardReaction", OperationInfo{Service: "Reactions", Operation: "CreateCard", ResourceType: "card_reaction", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateCardReaction"), fmt.Sprintf("/cards/%s/reactions.json", cardNumber), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Reaction
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// CreateComment creates a reaction.
func (s *ReactionsService) CreateComment(ctx context.Context, cardNumber string, commentID string, req *generated.CreateCommentReactionRequest) (_ *generated.Reaction, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "CreateCommentReaction", OperationInfo{Service: "Reactions", Operation: "CreateComment", ResourceType: "comment_reaction", IsMutation: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Post(withOperation(ctx, "CreateCommentReaction"), fmt.Sprintf("/cards/%s/comments/%s/reactions.json", cardNumber, commentID), req)
	if err != nil {
		return nil, nil, err
	}
	var result generated.Reaction
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return &result, resp, nil
}

// DeleteCard deletes a reaction.
func (s *ReactionsService) DeleteCard(ctx context.Context, cardNumber string, reactionID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteCardReaction", OperationInfo{Service: "Reactions", Operation: "DeleteCard", ResourceType: "card_reaction", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteCardReaction"), fmt.Sprintf("/cards/%s/reactions/%s", cardNumber, reactionID))
}

// DeleteComment deletes a reaction.
func (s *ReactionsService) DeleteComment(ctx context.Context, cardNumber string, commentID string, reactionID string) (_ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "DeleteCommentReaction", OperationInfo{Service: "Reactions", Operation: "DeleteComment", ResourceType: "comment_reaction", IsMutation: true})
	if err != nil {
		return nil, err
	}
	defer func() { endOperation(err) }()
	return s.client.Delete(withOperation(ctx, "DeleteCommentReaction"), fmt.Sprintf("/cards/%s/comments/%s/reactions/%s", cardNumber, commentID, reactionID))
}

// ListCard returns reactions.
func (s *ReactionsService) ListCard(ctx context.Context, cardNumber string) (_ []generated.Reaction, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListCardReactions", OperationInfo{Service: "Reactions", Operation: "ListCard", ResourceType: "card_reactions", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListCardReactions"), fmt.Sprintf("/cards/%s/reactions.json", cardNumber))
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Reaction
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}

// ListComment returns reactions.
func (s *ReactionsService) ListComment(ctx context.Context, cardNumber string, commentID string) (_ []generated.Reaction, _ *Response, err error) {
	ctx, endOperation, err := s.client.parent.startOperation(ctx, "ListCommentReactions", OperationInfo{Service: "Reactions", Operation: "ListComment", ResourceType: "comment_reactions", IsMutation: false})
	if err != nil {
		return nil, nil, err
	}
	defer func() { endOperation(err) }()
	resp, err := s.client.Get(withOperation(ctx, "ListCommentReactions"), fmt.Sprintf("/cards/%s/comments/%s/reactions.json", cardNumber, commentID))
	if err != nil {
		return nil, nil, err
	}
	var result []generated.Reaction
	if err := resp.UnmarshalData(&result); err != nil {
		return nil, resp, err
	}
	return result, resp, nil
}
