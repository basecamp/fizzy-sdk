// Code generated from openapi.json and behavior-model.json — DO NOT EDIT.
package fizzy

import "time"

// keyedOperations are the POST operations the spec does not mark
// idempotent, each with the retry block it declares. A call of one carries
// an Idempotency-Key, and retries under its block only while the client's
// API origin honours keys (README, "Idempotency keys").
//
// To update: run 'go run ./cmd/generate-services/' from the go directory.
var keyedOperations = map[string]RetryPolicy{
	"AssignCard":                {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"BulkReadNotifications":     {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CompleteJoin":              {MaxAttempts: 1},
	"CompleteSignup":            {MaxAttempts: 1},
	"ConfirmEmailAddressChange": {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateAccessToken":         {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateAccountExport":       {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateBoard":               {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateCard":                {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateCardReaction":        {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateColumn":              {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateComment":             {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateCommentReaction":     {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateDirectUpload":        {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreatePushSubscription":    {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateSession":             {MaxAttempts: 1},
	"CreateStep":                {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateUserDataExport":      {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"CreateWebhook":             {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"MoveColumnLeft":            {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"MoveColumnRight":           {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"PostponeCard":              {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"PublishCard":               {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"RedeemMagicLink":           {MaxAttempts: 1},
	"RegisterDevice":            {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"RequestEmailAddressChange": {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"SelfAssignCard":            {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"TagCard":                   {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
	"TriageCard":                {MaxAttempts: 3, RetryOn: []int{429, 503}, BaseDelay: 1000 * time.Millisecond, Backoff: "exponential"},
}
