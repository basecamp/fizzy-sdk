package fizzy

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// The storage hop's bounds (uploads.go, storage_stall.go). Every test here
// goes through the transport the client builds by default: none sets the
// storageTransport seam. Only the stall bound is shortened, through
// storageStall.

// blackHole is a storage service at a raw TCP listener: it accepts every
// connection and hands it to serve, counting them.
type blackHole struct {
	ln       net.Listener
	accepted atomic.Int32
	mu       sync.Mutex
	conns    []net.Conn
}

func newBlackHole(t *testing.T, serve func(net.Conn)) *blackHole {
	t.Helper()
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	return newBlackHoleOn(t, ln, serve)
}

func newBlackHoleOn(t *testing.T, ln net.Listener, serve func(net.Conn)) *blackHole {
	t.Helper()
	b := &blackHole{ln: ln}
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			b.accepted.Add(1)
			b.mu.Lock()
			b.conns = append(b.conns, conn)
			b.mu.Unlock()
			go serve(conn)
		}
	}()
	t.Cleanup(func() {
		_ = ln.Close()
		b.mu.Lock()
		defer b.mu.Unlock()
		for _, c := range b.conns {
			_ = c.Close()
		}
	})
	return b
}

func (b *blackHole) url() string {
	return "http://" + b.ln.Addr().String() + "/bucket/key?X-Amz-Signature=" + uploadSecret
}

// readsAndNeverAnswers takes the whole request and never says a word.
func readsAndNeverAnswers(conn net.Conn) { _, _ = io.Copy(io.Discard, conn) }

// neverReads takes nothing after the connection: the client's writes back up.
func neverReads(net.Conn) {}

// stallClient is a client whose storage PUT goes through the default storage
// transport with the stall bound shortened to stall.
func stallClient(s *upServer, stall time.Duration, opts ...ClientOption) *AccountClient {
	opts = append([]ClientOption{WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, opts...)
	c := NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "t"}, opts...)
	c.storageStall = stall
	return c.ForAccount("999")
}

// zeros is a stream source of n zero bytes.
func zeros(n int64) *RequestBody {
	return StreamBody("application/octet-stream", n, func() (io.ReadCloser, error) {
		return io.NopCloser(io.LimitReader(zeroReader{}, n)), nil
	})
}

type zeroReader struct{}

func (zeroReader) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

// assertStall checks err is the hop's stall in phase: a retryable network
// error whose cause is a net.Error timeout, not a cancellation or a deadline
// the caller set, naming the phase and none of the signed URL.
func assertStall(t *testing.T, err error, phase storagePhase) {
	t.Helper()
	e := asError(t, err)
	if e.Code != CodeNetwork || !e.Retryable {
		t.Errorf("code %s, retryable %v; want a retryable network error (%v)", e.Code, e.Retryable, err)
	}
	var netErr net.Error
	if !errors.As(err, &netErr) || !netErr.Timeout() {
		t.Errorf("not a net.Error timeout: %#v", err)
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("reads as a cancellation or deadline: %v", err)
	}
	if !strings.Contains(err.Error(), "while "+phase.String()) {
		t.Errorf("error doesn't name the phase %q: %v", phase, err)
	}
	if strings.Contains(rendered(err), uploadSecret) {
		t.Errorf("error renders the URL: %s", rendered(err))
	}
}

func TestDefaultStorageTransportBoundsTheConnection(t *testing.T) {
	tr, ok := defaultStorageTransport().(*http.Transport)
	if !ok {
		t.Fatalf("default storage transport is %T", defaultStorageTransport())
	}
	if tr.TLSHandshakeTimeout != storageTLSHandshakeTimeout || tr.DialContext == nil {
		t.Errorf("TLS handshake %s, dialer set %v", tr.TLSHandshakeTimeout, tr.DialContext != nil)
	}
	// The watchdog bounds the answer; a transport timer would race it and
	// name no phase.
	if tr.ResponseHeaderTimeout != 0 {
		t.Errorf("ResponseHeaderTimeout = %s", tr.ResponseHeaderTimeout)
	}
	if tr.HTTP2 == nil || tr.HTTP2.WriteByteTimeout != storageStallTimeout {
		t.Errorf("HTTP/2 write bound = %+v", tr.HTTP2)
	}
	if api := newDefaultTransport().(*http.Transport); api.TLSHandshakeTimeout != 10*time.Second || api.ResponseHeaderTimeout != 0 {
		t.Errorf("the API transport changed: TLS %s, headers %s", api.TLSHandshakeTimeout, api.ResponseHeaderTimeout)
	}
}

// An application's ResponseHeaderTimeout or TLS dial hooks on
// http.DefaultTransport, which the storage transport clones, are for its own
// traffic: the storage hop's connection and answer wait stay the SDK's bounds.
func TestStorageTransportClearsInheritedTimersAndDialHooks(t *testing.T) {
	def := http.DefaultTransport.(*http.Transport)
	savedHeader, savedTLS, savedTLSOld := def.ResponseHeaderTimeout, def.DialTLSContext, def.DialTLS //nolint:staticcheck // restoring the deprecated hook too
	def.ResponseHeaderTimeout = time.Second
	def.DialTLSContext = func(context.Context, string, string) (net.Conn, error) { return nil, errors.New("app dial") }
	def.DialTLS = func(string, string) (net.Conn, error) { return nil, errors.New("app dial") } //nolint:staticcheck // the deprecated hook is inherited too
	t.Cleanup(func() {
		def.ResponseHeaderTimeout, def.DialTLSContext, def.DialTLS = savedHeader, savedTLS, savedTLSOld //nolint:staticcheck // restoring the deprecated hook
	})

	tr := newStorageTransport().(*http.Transport)
	if tr.ResponseHeaderTimeout != 0 {
		t.Errorf("ResponseHeaderTimeout = %s, want 0", tr.ResponseHeaderTimeout)
	}
	if tr.DialTLSContext != nil || tr.DialTLS != nil { //nolint:staticcheck // checking the deprecated hook too
		t.Errorf("inherited TLS dial hooks: DialTLSContext set %v, DialTLS set %v", tr.DialTLSContext != nil, tr.DialTLS != nil) //nolint:staticcheck // as above
	}
}

func TestUploadStorageThatNeverAnswersIsANetworkTimeout(t *testing.T) {
	const stall = 300 * time.Millisecond
	storage := newBlackHole(t, readsAndNeverAnswers)
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.url() }

	start := time.Now()
	_, err := stallClient(s, stall, WithMaxRetries(2)).Uploads().Upload(context.Background(), hello(), pngOpts())
	elapsed := time.Since(start)

	assertStall(t, err, phaseAwaiting)
	if n := storage.accepted.Load(); n != 2 {
		t.Errorf("%d connections, want 2: a stall is resent like any network failure", n)
	}
	if elapsed < 2*stall || elapsed > 10*stall {
		t.Errorf("took %s; want two stall bounds of %s", elapsed, stall)
	}
}

func TestUploadStorageThatStopsReadingTheBodyIsANetworkTimeout(t *testing.T) {
	const stall = 300 * time.Millisecond
	storage := newBlackHole(t, neverReads)
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.url() }

	// Far more than loopback's socket buffers hold, so the transport's
	// writes back up while the body is still being sent.
	var sent atomic.Int64
	_, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), zeros(256<<20),
		&UploadOptions{Filename: "big.bin", OnProgress: func(n, _ int64) { sent.Store(n) }})

	assertStall(t, err, phaseSending)
	if n := sent.Load(); n <= 0 || n >= 256<<20 {
		t.Errorf("progress stopped at %d bytes; want part of the body sent", n)
	}
}

func TestUploadStorageWhoseAnswerBodyStallsReturnsTheStatus(t *testing.T) {
	for status, wantErr := range map[string]bool{"200 OK": false, "503 Service Unavailable": true} {
		t.Run(status, func(t *testing.T) {
			const stall = 300 * time.Millisecond
			storage := newBlackHole(t, func(conn net.Conn) {
				req, err := http.ReadRequest(bufio.NewReader(conn))
				if err != nil {
					return
				}
				_, _ = io.Copy(io.Discard, req.Body)
				// Promises a body and sends a little of it.
				_, _ = io.WriteString(conn, "HTTP/1.1 "+status+"\r\nContent-Length: 100\r\n\r\nabc")
			})
			s := newUpServer(t)
			s.putURL = func(string) string { return storage.url() }

			start := time.Now()
			_, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), hello(), pngOpts())
			if elapsed := time.Since(start); elapsed > 10*stall {
				t.Errorf("took %s; the drain should give up after %s", elapsed, stall)
			}
			if wantErr {
				if e := asError(t, err); e.HTTPStatus != 503 {
					t.Errorf("err = %v; want the 503", err)
				}
			} else if err != nil {
				t.Errorf("a 2xx whose body stalls is still stored: %v", err)
			}
		})
	}
}

// TestUploadOverHTTP2ThatNeverAnswersIsANetworkTimeout runs the hop over a
// negotiated HTTP/2 connection, whose request body and answer go through
// net/http's other client. The transport is the default storage transport's
// own clone, given only the test server's root certificate.
func TestUploadOverHTTP2ThatNeverAnswersIsANetworkTimeout(t *testing.T) {
	const stall = 300 * time.Millisecond
	done := make(chan struct{})
	var proto atomic.Int32
	storage := httptest.NewUnstartedServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		proto.Store(int32(r.ProtoMajor))
		_, _ = io.Copy(io.Discard, r.Body)
		<-done
	}))
	storage.EnableHTTP2 = true
	storage.StartTLS()
	t.Cleanup(storage.Close)
	t.Cleanup(func() { close(done) })

	s := newUpServer(t)
	s.putURL = func(string) string { return storage.URL + "/bucket/key?X-Amz-Signature=" + uploadSecret }
	tr := defaultStorageTransport().(*http.Transport).Clone()
	tr.TLSClientConfig = storage.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	c := NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "t"}, WithMaxRetries(1))
	c.storageTransport, c.storageStall = tr, stall

	_, err := c.ForAccount("999").Uploads().Upload(context.Background(), hello(), pngOpts())
	assertStall(t, err, phaseAwaiting)
	if p := proto.Load(); p != 2 {
		t.Errorf("the PUT went over HTTP/%d, not HTTP/2", p)
	}
}

// TestUploadTLSHandshakeTimeoutNamesThePhase: a host that takes the
// connection and never speaks TLS fails at the transport's own 10 seconds,
// not the stall bound, as the same timeout naming the phase rather than as a
// deadline the caller never set.
func TestUploadTLSHandshakeTimeoutNamesThePhase(t *testing.T) {
	if testing.Short() {
		t.Skip("waits out the 10 s TLS handshake bound")
	}
	storage := newBlackHole(t, readsAndNeverAnswers)
	s := newUpServer(t)
	s.putURL = func(string) string {
		return "https://" + storage.ln.Addr().String() + "/bucket/key?X-Amz-Signature=" + uploadSecret
	}
	start := time.Now()
	_, err := stallClient(s, time.Minute, WithMaxRetries(1)).Uploads().Upload(context.Background(), hello(), pngOpts())
	elapsed := time.Since(start)
	assertStall(t, err, phaseConnecting)
	if !strings.Contains(err.Error(), "timed out while") {
		t.Errorf("not the transport's bound: %v", err)
	}
	if elapsed < storageTLSHandshakeTimeout || elapsed > storageTLSHandshakeTimeout+5*time.Second {
		t.Errorf("took %s; want the %s TLS bound", elapsed, storageTLSHandshakeTimeout)
	}
}

// TestUploadSlowSourceIsNotAStall: the bound times the transport, not the
// caller's source. A source slower than the bound between reads (a pipe, a
// network file system) is not the storage service stalling.
func TestUploadSlowSourceIsNotAStall(t *testing.T) {
	const stall = 100 * time.Millisecond
	s := newUpServer(t)
	s.putHeaders = map[string]string{}
	slow := StreamBody("application/octet-stream", 3, func() (io.ReadCloser, error) {
		return io.NopCloser(&slowReader{r: strings.NewReader("abc"), pause: 2 * stall}), nil
	})
	if _, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), slow,
		&UploadOptions{Filename: "slow.txt"}); err != nil {
		t.Fatalf("a slow source was taken for a stall: %v", err)
	}
}

// TestUploadSlowSourceOpenIsNotAStall: opening the source is the caller's
// time too, so a stream factory slower than the bound doesn't fail the
// resend, which reopens it under its own attempt's clock.
func TestUploadSlowSourceOpenIsNotAStall(t *testing.T) {
	const stall = 100 * time.Millisecond
	s := newUpServer(t)
	s.putHeaders = map[string]string{}
	s.puts = []func(w http.ResponseWriter, r *http.Request){
		func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Retry-After", "0")
			w.WriteHeader(http.StatusServiceUnavailable)
		},
	}
	slow := StreamBody("application/octet-stream", 3, func() (io.ReadCloser, error) {
		time.Sleep(3 * stall)
		return io.NopCloser(strings.NewReader("abc")), nil
	})
	if _, err := stallClient(s, stall, WithMaxRetries(2)).Uploads().Upload(context.Background(), slow,
		&UploadOptions{Filename: "slow.txt"}); err != nil {
		t.Fatalf("a slow source open was taken for a stall: %v", err)
	}
}

// slowReader yields a byte at a time, pausing before each.
type slowReader struct {
	r     io.Reader
	pause time.Duration
}

func (s *slowReader) Read(p []byte) (int, error) {
	time.Sleep(s.pause)
	return s.r.Read(p[:min(len(p), 1)])
}

// TestUploadStorageWhoseAnswerBodyDribblesIsReadWhole: bytes of the answer
// re-arm the bound as request-body bytes do, so an answer that keeps coming
// is drained to its end, past several bounds, rather than cut at the first.
func TestUploadStorageWhoseAnswerBodyDribblesIsReadWhole(t *testing.T) {
	const (
		stall  = 400 * time.Millisecond
		pieces = 8
		pause  = 100 * time.Millisecond
	)
	wrote := make(chan error, 1)
	storage := newBlackHole(t, func(conn net.Conn) {
		req, err := http.ReadRequest(bufio.NewReader(conn))
		if err != nil {
			wrote <- err
			return
		}
		_, _ = io.Copy(io.Discard, req.Body)
		_, err = fmt.Fprintf(conn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", pieces)
		for i := 0; i < pieces && err == nil; i++ {
			time.Sleep(pause)
			_, err = io.WriteString(conn, "x")
		}
		// The client closes the connection only after reading the whole
		// answer, so a cut drain shows here as a reset or an early EOF.
		if err == nil {
			_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
			_, err = conn.Read(make([]byte, 1))
			if errors.Is(err, os.ErrDeadlineExceeded) {
				err = nil // still open and reusable: read whole
			}
		}
		wrote <- err
	})
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.url() }

	if _, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if err := <-wrote; err != nil {
		t.Errorf("the answer was cut: %v", err)
	}
}

// TestUploadSlowButProgressingStorageSucceeds is what separates the stall
// bound from a cap on the whole transfer: storage reads the body in bursts
// with a pause after each, never as long as the bound, so the PUT takes
// several bounds in all. Storage's receive buffer is fixed small (on Linux an
// autotuned one can grow to tcp_rmem's max, 32 MiB on some hosts), so what is
// in flight between the transport and storage is about the sender's buffer
// (tcp_wmem's or macOS's 4 MiB at most), under one burst: once the transport
// has written the last byte, storage has at most one pause of reading left,
// and the wait for the answer stays under the bound too.
func TestUploadSlowButProgressingStorageSucceeds(t *testing.T) {
	const (
		stall  = 500 * time.Millisecond
		burst  = 8 << 20
		pause  = 150 * time.Millisecond
		bursts = 10
	)
	var took atomic.Int64
	storage := newBlackHoleOn(t, smallWindowListener(t, 256<<10), func(conn net.Conn) {
		req, err := http.ReadRequest(bufio.NewReader(conn))
		if err != nil {
			return
		}
		start := time.Now()
		for {
			n, err := io.CopyN(io.Discard, req.Body, burst)
			if n > 0 {
				time.Sleep(pause)
			}
			if err != nil {
				break
			}
		}
		took.Store(int64(time.Since(start)))
		_, _ = io.WriteString(conn, "HTTP/1.1 204 No Content\r\n\r\n")
	})
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.url() }

	start := time.Now()
	_, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), zeros(bursts*burst),
		&UploadOptions{Filename: "slow.bin"})
	if err != nil {
		t.Fatalf("a slow but progressing upload failed: %v", err)
	}
	if elapsed, reading := time.Since(start), time.Duration(took.Load()); elapsed < 3*stall || reading < 3*stall {
		t.Fatalf("took %s (storage read for %s); the test needs at least %s to tell a stall bound from a whole-transfer cap", elapsed, reading, 3*stall)
	}
	if n := storage.accepted.Load(); n != 1 {
		t.Errorf("%d connections; want one PUT, unresent", n)
	}
}

// TestUploadThroughABlackHoleProxyIsANetworkTimeout sends the PUT for an https
// URL through an HTTP proxy that takes the CONNECT and never answers. The
// default transport reads the proxy from the environment once per process, so
// the test runs itself again in a child with HTTPS_PROXY set.
func TestUploadThroughABlackHoleProxyIsANetworkTimeout(t *testing.T) {
	if os.Getenv("FIZZY_STALL_PROXY_CHILD") == "1" {
		blackHoleProxyChild(t)
		return
	}
	proxy, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = proxy.Close() })
	connects := make(chan string, 4)
	go func() {
		for {
			conn, err := proxy.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { _ = conn.Close() })
			go func() {
				line, _ := bufio.NewReader(conn).ReadString('\n')
				connects <- strings.TrimSpace(line)
			}()
		}
	}()

	cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestUploadThroughABlackHoleProxyIsANetworkTimeout$", "-test.v")
	env := []string{"FIZZY_STALL_PROXY_CHILD=1", "HTTPS_PROXY=http://" + proxy.Addr().String(), "HTTP_PROXY="}
	for _, kv := range os.Environ() {
		switch name, _, _ := strings.Cut(kv, "="); strings.ToUpper(name) {
		case "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "REQUEST_METHOD":
		default:
			env = append(env, kv)
		}
	}
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("child failed: %v\n%s", err, out)
	}
	select {
	case line := <-connects:
		if line != "CONNECT storage.fizzy-sdk.test:443 HTTP/1.1" {
			t.Errorf("proxy saw %q; want the CONNECT for the storage host", line)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("the proxy saw no request; the hop went around it\n%s", out)
	}
}

func blackHoleProxyChild(t *testing.T) {
	const stall = 500 * time.Millisecond
	s := newUpServer(t)
	s.putURL = func(string) string {
		return "https://storage.fizzy-sdk.test/bucket/key?X-Amz-Signature=" + uploadSecret
	}
	start := time.Now()
	_, err := stallClient(s, stall, WithMaxRetries(1)).Uploads().Upload(context.Background(), hello(), pngOpts())
	assertStall(t, err, phaseConnecting)
	if elapsed := time.Since(start); elapsed > 10*stall {
		t.Errorf("took %s", elapsed)
	}
}
