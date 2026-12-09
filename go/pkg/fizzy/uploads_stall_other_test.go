//go:build !unix

package fizzy

import (
	"net"
	"testing"
)

// smallWindowListener listens on loopback; the receive buffer is left to the
// platform here.
func smallWindowListener(t *testing.T, _ int) net.Listener {
	t.Helper()
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	return ln
}
