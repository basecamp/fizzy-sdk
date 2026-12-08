package fizzy

import (
	"fmt"
	"net/url"
)

// renderPath fills a generated path template's %s verbs with the operation's
// path arguments, each escaped as one path segment, so a value carrying "/",
// "?", "#" or "%" stays inside its own segment instead of changing the request
// target. Values that cannot be one segment (see checkPathParams) are refused
// as a usage error before anything is sent.
func renderPath(operationID, template string, values ...string) (string, error) {
	if err := checkPathParams(operationID, values...); err != nil {
		return "", err
	}
	args := make([]any, len(values))
	for i, value := range values {
		args[i] = url.PathEscape(value)
	}
	return fmt.Sprintf(template, args...), nil
}

// checkPathParams refuses path arguments that escaping cannot keep inside one
// segment: an empty value collapses its segment, and "." and ".." are dot
// segments a server or proxy resolves against the rest of the path. The Rust
// SDK's route fill refuses the same three.
func checkPathParams(operationID string, values ...string) error {
	for _, value := range values {
		if value == "" || value == "." || value == ".." {
			return ErrUsage(fmt.Sprintf("%s: %q is not a path parameter value", operationID, value))
		}
	}
	return nil
}
