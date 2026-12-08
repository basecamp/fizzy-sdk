package fizzy

import (
	"context"
	"time"
)

// activeOperationKey marks a context already inside a generated operation's
// hooks, holding an activeOperation.
type activeOperationKey struct{}

// activeOperation is the generated operation a context is inside: its id and
// the OperationInfo its hooks were given, which an executor is given too.
type activeOperation struct {
	id   string
	info OperationInfo
}

// startOperation opens a generated operation's hooks, as every generated
// service method does first: OnOperationGate (when the hooks are
// GatingHooks), then OnOperationStart. It returns the context the start hook
// returned, which every request of the operation is sent on, and the end to
// defer with the method's error.
//
// A call already inside the same operation fires nothing: a page sibling
// (ListPage) is one operation, so the list method it runs for the first page,
// and the path probe that checks a continuation, add no pair of their own.
//
// A gate that refuses ends the call with its error before OnOperationStart,
// and no OnOperationEnd follows.
func (c *Client) startOperation(ctx context.Context, operationID string, op OperationInfo) (context.Context, func(error), error) {
	if active, ok := ctx.Value(activeOperationKey{}).(activeOperation); ok && active.id == operationID {
		return ctx, func(error) {}, nil
	}
	if gater, ok := c.hooks.(GatingHooks); ok {
		gated, err := gater.OnOperationGate(ctx, op)
		if err != nil {
			return ctx, nil, err
		}
		ctx = gated
	}
	start := time.Now()
	ctx = c.hooks.OnOperationStart(ctx, op)
	ctx = context.WithValue(ctx, activeOperationKey{}, activeOperation{id: operationID, info: op})
	opCtx := ctx
	return ctx, func(err error) {
		c.hooks.OnOperationEnd(opCtx, op, err, time.Since(start))
	}, nil
}
