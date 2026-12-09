//go:build fizzyconformance

package fizzy

import "time"

// SetStorageStallTimeoutForConformance shortens c's storage stall bound
// (storageStallTimeout) to d, so the conformance runner's
// storageStallTimeoutMs cases can hold a storage PUT open past it without
// waiting two minutes. It is compiled only under the fizzyconformance build
// tag, which only the conformance runner sets: the bound is a constant, not
// configuration, and no default build exports a way to change it.
func SetStorageStallTimeoutForConformance(c *Client, d time.Duration) {
	c.storageStall = d
}
