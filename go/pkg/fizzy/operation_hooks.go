package fizzy

import (
	"context"
	"time"
)

// activeOperationKey marks a context inside a generated operation's hooks,
// holding an activeOperation, for the executor seam to name the operation.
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
// Every public call is its own operation, whatever context it is given. A
// page sibling (ListPage) reads its first page, and probes a continuation's
// path, through the list's unhooked private method, so it is one operation.
//
// A gate that refuses ends the call with its error before OnOperationStart,
// and no OnOperationEnd follows.
func (c *Client) startOperation(ctx context.Context, operationID string, op OperationInfo) (context.Context, func(error), error) {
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
