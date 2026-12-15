package fizzy

import (
	"bytes"
	"context"
	"crypto/md5" //nolint:gosec // Content-MD5 is a checksum the storage service compares, not a security measure
	"encoding/base64"
	"errors"
	"fmt"
	"hash"
	"io"
	"mime"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// One-call upload (README "Uploads"), ported from basecamp-sdk's
// AttachmentsService.Upload (#1159, #1187) onto Fizzy's plain Active Storage
// direct uploads. Where Fizzy differs from Basecamp:
//
//   - There is no API route for the PUT, so there is no generated operation for
//     it: the composite follows the create's direct_upload.url, which Basecamp
//     never does. That URL is a storage service's (S3 presigned, off the API's
//     origin) or the Disk service's (on the API's own origin), and either way it
//     authenticates the PUT by itself, so the PUT carries no client credential.
//   - Content-MD5 is not optional: Active Storage takes it as blob.checksum at
//     create, so every source is hashed before the create.
//   - No 24-hour window and no 507 hint. The URL lasts as long as the server's
//     Active Storage settings say (Fizzy sets
//     service_urls_for_direct_uploads_expire_in); the SDK assumes no lifetime.
//   - The result is an UploadedFile, embedded as <action-text-attachment>.

// UploadOptions are Upload's optional settings.
type UploadOptions struct {
	// Filename names the file. Defaults to the base name of a file source's
	// Path; required for a bytes or stream source.
	Filename string
	// ContentType is the file's MIME type. Defaults to the source's
	// ContentType, else the type Filename's extension names, else
	// application/octet-stream. An empty string is unset.
	ContentType string
	// OnProgress, when set, is told how many bytes of the storage PUT have
	// been sent and the total. A resend starts again from zero. It is called
	// with sent == total once the PUT has succeeded. Defaults to the source's
	// OnProgress. The hash taken before the create reports nothing.
	OnProgress func(sent, total int64)
}

// UploadedFile is a file Upload has stored. Embed it in rich text (a card's
// description, a comment) with RichTextTag, which uses AttachableSGID; set a
// card's image with SignedID.
type UploadedFile struct {
	SignedID       string `json:"signed_id"`
	AttachableSGID string `json:"attachable_sgid"`
	Filename       string `json:"filename"`
	ContentType    string `json:"content_type"`
	ByteSize       int64  `json:"byte_size"`
}

var richTextAttrEscaper = strings.NewReplacer(
	"&", "&amp;",
	"<", "&lt;",
	">", "&gt;",
	"\"", "&quot;",
	"'", "&#39;",
)

// RichTextTag renders the file as rich text:
// <action-text-attachment sgid="…"></action-text-attachment>, with
// caption="…" when caption is non-empty. Attribute values are escaped for an
// HTML attribute.
func (f *UploadedFile) RichTextTag(caption string) string {
	captionAttr := ""
	if caption != "" {
		captionAttr = ` caption="` + richTextAttrEscaper.Replace(caption) + `"`
	}
	return `<action-text-attachment sgid="` + richTextAttrEscaper.Replace(f.AttachableSGID) + `"` + captionAttr + `></action-text-attachment>`
}

// The hints Upload adds to a refused storage PUT that carries none, word for
// word in every SDK.
const (
	uploadForbiddenHint = "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload."
	uploadNotFoundHint  = "The upload's URL has expired or was never valid. Start a new upload."
	uploadMismatchHint  = "The file sent didn't match the size, type or checksum its upload was created with."
)

// Upload stores a file in one call: it hashes the source, creates a direct
// upload (the generated CreateDirectUpload, so request options in ctx and the
// client's hooks apply to it as to any generated call), and PUTs the bytes to
// the direct_upload.url the create answered, with the headers it named.
//
// source is a RequestBody: BytesBody, FileBody, or StreamBody with its exact
// Length and an Open that yields the same bytes on every call. A stream of
// unknown length (Length zero or less) is a usage error before any request;
// send zero bytes as BytesBody (nil or empty) or an empty file. The source is
// read once for the Content-MD5 Active Storage requires at create, opened a
// second time before the create (so a source that can't be read twice is a
// usage error before a blob is staged; that opening carries the first PUT),
// and again for each resend; it is never held in memory. Each attempt sends
// exactly the hashed size: a longer source is cut there, and one that ends
// early or fails to read is a usage error, never resent. A source edited at
// the same length is refused by the storage service, which checks the
// Content-MD5 the create fixed (a 422 from the Disk service, a 400 from S3),
// and that refusal is returned. A storage 2xx is success. The bytes must stay
// the same until Upload returns. The source is not modified.
//
// The PUT ("storage hop") goes to the storage service, not the API: it never
// passes through the client's executor, transport, auth strategy, cookie jar,
// ETag cache or hooks, carries none of ctx's request-option headers, follows no
// redirect, and sends exactly direct_upload.headers, an exact Content-Length and
// the SDK's User-Agent. Network errors and 429, 502, 503 and 504 are resent from
// the first byte, with the same headers, under the client's retry settings
// (WithMaxRetries, WithBaseDelay; Retry-After honoured); a cap of 0 or 1 is one
// attempt, as is ctx marked WithNoRetry. The create is never resent. No error or
// log line renders more of the URL than its origin: it is a credential.
//
// The PUT is bounded wherever no bytes move, never as a whole, so a large file
// on a slow link still goes: 40 seconds to have a connection (dial, TLS
// handshake and a proxy's CONNECT as one budget, under whatever dialer the
// process installed), and two minutes in which the transport takes no byte of
// the file, the storage service doesn't answer once the file is sent, or its
// answer delivers no byte. A stall, or a bound of the transport's own lapsing,
// fails the attempt as a retryable CodeNetwork error naming the phase, whose cause is a net.Error with Timeout true (neither
// context.Canceled nor context.DeadlineExceeded: the caller cancelled nothing
// and set no deadline), and is resent like any network failure, so a storage
// host that never answers costs a stall per attempt plus backoff: about six
// minutes at the default three attempts. A stall in the answer's body, once
// its status has come, ends the read and leaves the status standing. Time
// spent reading the caller's source is not counted. WithTimeout bounds API
// requests, not this PUT; a deadline on ctx bounds both.
//
// A failure after the create leaves an unattached blob, which Active Storage
// purges on its own. The URL expires; after a refusal, start a new upload.
func (s *UploadsService) Upload(ctx context.Context, source *RequestBody, opts *UploadOptions) (*UploadedFile, error) {
	if opts == nil {
		opts = &UploadOptions{}
	}
	if err := validateUploadSource(source); err != nil {
		return nil, err
	}

	body := *source
	filename := opts.Filename
	if filename == "" && body.Path != "" {
		filename = filepath.Base(body.Path)
	}
	if filename == "" {
		return nil, ErrUsage("filename is required for a bytes or stream upload")
	}

	var size int64
	switch {
	case body.Bytes != nil:
		size = int64(len(body.Bytes))
	case body.Path != "":
		info, err := os.Stat(body.Path)
		if err != nil {
			// The caller's own path error: it can't carry the create's answer
			// or the signed URL, and keeps errors.Is(err, fs.ErrNotExist).
			return nil, &Error{Code: CodeUsage, Message: "the upload file can't be read", Cause: err}
		}
		if info.IsDir() {
			return nil, ErrUsage("upload path is a directory")
		}
		size = info.Size()
	case body.Length > 0:
		size = body.Length
	default:
		// A stream of unknown length can't be sent with an exact
		// Content-Length, which S3 presigns and the Disk service compares.
		return nil, ErrUsage("a stream upload needs its exact length; send zero bytes as BytesBody")
	}
	body.Length = size
	if size == 0 {
		// Sent as empty bytes, so the PUT carries Content-Length: 0.
		body.Bytes, body.Path, body.Open = []byte{}, "", nil
	}

	contentType := opts.ContentType
	if contentType == "" {
		contentType = body.ContentType
	}
	if contentType == "" {
		contentType = contentTypeForFilename(filename)
	}
	body.ContentType = contentType

	onProgress := opts.OnProgress
	if onProgress == nil {
		onProgress = source.OnProgress
	}
	body.OnProgress = nil

	// Hashed before the create, which requires it, from the source itself.
	checksum, err := hashUploadSource(&body, size)
	if err != nil {
		return nil, err
	}
	// Opened again before the create, so a source that can't be read twice
	// is refused before a blob is staged. This opening carries the first PUT.
	first, err := reopenUploadSource(&body, size)
	if err != nil {
		return nil, err
	}
	defer func() {
		if first != nil {
			_ = first.Close()
		}
	}()

	created, resp, err := s.CreateDirectUpload(ctx, &generated.CreateDirectUploadRequest{
		Blob: generated.DirectUploadBlob{
			Filename:    filename,
			ContentType: contentType,
			ByteSize:    size,
			Checksum:    checksum,
		},
	})
	if err != nil {
		var apiErr *Error
		if resp != nil && !errors.As(err, &apiErr) {
			// The create answered 2xx with a body that isn't a direct upload.
			// The decode error can quote that body, which holds the signed
			// URL, so none of it is kept.
			return nil, &Error{Code: CodeAPI, Message: "direct upload response is not a direct upload object", HTTPStatus: resp.StatusCode}
		}
		return nil, err
	}
	c := s.client.parent
	target, headers, err := validateDirectUpload(created, c.devHosts)
	if err != nil {
		return nil, err
	}

	firstPut := first
	first = nil // putToStorage owns it now
	if err := c.putToStorage(ctx, target, headers, &body, firstPut, size, onProgress); err != nil {
		return nil, err
	}

	return &UploadedFile{
		SignedID:       created.SignedId,
		AttachableSGID: created.AttachableSgid,
		Filename:       firstNonEmpty(created.Filename, filename),
		ContentType:    firstNonEmpty(created.ContentType, contentType),
		ByteSize:       firstPositive(created.ByteSize, size),
	}, nil
}

// validateUploadSource checks that a source has exactly one of Bytes, Path or
// Open.
func validateUploadSource(b *RequestBody) error {
	if b == nil {
		return ErrUsage("upload source is required")
	}
	sources := 0
	if b.Bytes != nil {
		sources++
	}
	if b.Path != "" {
		sources++
	}
	if b.Open != nil {
		sources++
	}
	if sources != 1 {
		return ErrUsage("upload source needs exactly one source: Bytes, Path or Open")
	}
	return nil
}

// hashUploadSource reads body once from its start and returns its Content-MD5,
// refusing a source that yields other than size bytes: a file that changed
// since it was measured, or a stream whose Length is wrong would otherwise
// be created at one size and sent at another.
func hashUploadSource(body *RequestBody, size int64) (string, error) {
	rc, err := body.Reader()
	if err != nil {
		return "", sourceError(err)
	}
	defer func() { _ = rc.Close() }()
	h := newContentMD5()
	if _, err := io.Copy(h, rc); err != nil {
		return "", sourceError(err)
	}
	if h.Len() != size {
		return "", ErrUsage(fmt.Sprintf("the upload source yielded %d bytes, not the %d it was measured at", h.Len(), size))
	}
	return h.Sum(), nil
}

// reopenUploadSource opens body a second time and reads its first byte, which
// a one-shot factory (one that fails, or yields nothing, once its stream is
// spent) can't give, and returns that opening whole for the first PUT. A size-0
// source is sent as empty bytes and needs no second opening.
func reopenUploadSource(body *RequestBody, size int64) (io.ReadCloser, error) {
	if size == 0 {
		return nil, nil
	}
	rc, err := body.Reader()
	if err != nil {
		return nil, &Error{Code: CodeUsage, Message: "the upload source can't be opened a second time; Upload reads it once to hash and again to send", Cause: err}
	}
	var head [1]byte
	if _, err := io.ReadFull(rc, head[:]); err != nil {
		_ = rc.Close()
		return nil, ErrUsage("the upload source yielded nothing when opened a second time; Upload reads it once to hash and again to send, so Open must start it afresh each call")
	}
	return struct {
		io.Reader
		io.Closer
	}{io.MultiReader(bytes.NewReader(head[:]), rc), rc}, nil
}

// sourceError is a usage error for a failure reading the caller's own source,
// keeping its cause: the source is the caller's, never the create's answer or
// the signed URL.
func sourceError(err error) error {
	return &Error{Code: CodeUsage, Message: "the upload source failed while it was read", Cause: err}
}

// contentMD5 computes a Content-MD5 (RFC 1864: the padded standard base64 of
// the 16-byte MD5, RFC 1321) incrementally, with the standard library's MD5.
type contentMD5 struct {
	h hash.Hash
	n int64
}

func newContentMD5() *contentMD5 {
	return &contentMD5{h: md5.New()} //nolint:gosec // a checksum, not security
}

// Write adds p to the digest. It never fails.
func (c *contentMD5) Write(p []byte) (int, error) {
	n, _ := c.h.Write(p)
	c.n += int64(n)
	return n, nil
}

// Len is how many bytes have been written.
func (c *contentMD5) Len() int64 { return c.n }

// Sum is the Content-MD5 of everything written.
func (c *contentMD5) Sum() string {
	return base64.StdEncoding.EncodeToString(c.h.Sum(nil))
}

// skippedStorageHeaders are framing and routing headers a direct_upload.headers
// map could name, which the transport owns.
var skippedStorageHeaders = map[string]bool{
	"Host":              true,
	"Content-Length":    true,
	"Transfer-Encoding": true,
	"Connection":        true,
}

// validateDirectUpload checks the create's answer before any PUT: the ids and
// URL are present (else an api_error), the URL is absolute https, or plain http
// only where the client's base-URL policy allows it (localhost, or a host
// WithDevelopmentHTTPHosts listed: permitsCleartext), and carries no
// userinfo (else a usage error naming at most its origin), and the headers are
// ones net/http can send (else an api_error).
func validateDirectUpload(d *generated.DirectUpload, devHosts *devHostSet) (*url.URL, http.Header, error) {
	if d == nil {
		return nil, nil, ErrAPI(http.StatusOK, "direct upload response is empty")
	}
	switch {
	case d.SignedId == "":
		return nil, nil, ErrAPI(http.StatusOK, "direct upload response has no signed_id")
	case d.AttachableSgid == "":
		return nil, nil, ErrAPI(http.StatusOK, "direct upload response has no attachable_sgid")
	case d.DirectUpload.Url == "":
		return nil, nil, ErrAPI(http.StatusOK, "direct upload response has no direct_upload.url")
	}

	raw := d.DirectUpload.Url
	u, err := url.Parse(raw)
	if err != nil {
		return nil, nil, ErrUsage("direct_upload.url does not parse as a URL")
	}
	if !u.IsAbs() || u.Host == "" {
		return nil, nil, ErrUsage("direct_upload.url must be an absolute URL")
	}
	if u.User != nil {
		return nil, nil, ErrUsage("direct_upload.url must not carry a username or password; got one on " + describeOrigin(raw))
	}
	switch {
	case u.Scheme == "https":
	case u.Scheme == "http" && permitsCleartext(raw, devHosts):
		// The client's own plain-HTTP policy for its base URL (NewClient).
	default:
		return nil, nil, ErrUsage("direct_upload.url must use HTTPS; refusing to send the file to " + describeOrigin(raw))
	}

	headers := make(http.Header, len(d.DirectUpload.Headers))
	for name, value := range d.DirectUpload.Headers {
		if !isHTTPToken(name) || hasControlByte(value) {
			return nil, nil, ErrAPI(http.StatusOK, "direct_upload.headers names a header that can't be sent")
		}
		if skippedStorageHeaders[http.CanonicalHeaderKey(name)] {
			continue
		}
		headers.Set(name, value)
	}
	return u, headers, nil
}

// The storage hop's bounds, both putOnce's watchdog's. Every phase in which no
// bytes move is bounded; the transfer as a whole is not, so a large file on a
// slow link still goes.
const (
	// storageConnectTimeout bounds everything before the attempt has a
	// connection (httptrace's GotConn): dial, TLS handshake and a proxy's
	// CONNECT, as one budget. The watchdog ends it through the request's
	// context, so it holds whatever dialer the process installed; a tighter
	// bound of the transport's own (http.DefaultTransport's 30 s dial and
	// 10 s handshake) still lapses first.
	storageConnectTimeout = 40 * time.Second
	// storageStallTimeout is how long the PUT may go with no bytes moving
	// before it fails as a network timeout: no request-body bytes taken by
	// the transport, no answer once the body is sent, or no answer-body
	// bytes delivered.
	storageStallTimeout = 2 * time.Minute
)

// defaultStorageTransport is the transport every client's storage PUT goes through
// unless the client has its own (a test seam): a clone of http.DefaultTransport,
// its pool settings included, never WithTransport's or WithHTTPClient's, since a caller's
// transport may add a credential to every request it sends. It asks for no
// compression, so the PUT carries no header the direct upload didn't name
// beyond Content-Length and User-Agent, and it presents no TLS client
// certificate. Every other field is left as the process has it (its dialer,
// proxy, trusted roots and timers): the hop's bounds are the watchdog's,
// through the request's context, not the transport's.
var defaultStorageTransport = sync.OnceValue(newStorageTransport)

// newStorageTransport clones http.DefaultTransport less any TLS client
// certificate: a process that configured one there for its own peers would
// otherwise present it to the storage host, a third party, and a client
// certificate is a credential. The session cache goes too, since a resumed
// session restores the identity an earlier handshake presented. The clone's
// TLS config is its own, so the process default is left as it was.
//
// DialTLSContext and DialTLS stay, as basecamp-sdk's download hop 2 keeps
// them: a process installs one to make every handshake its own way (a tunnel,
// another TLS stack, roots kept in the dialer), and clearing it would hand the
// storage hop to net/http's handshake, which that process may not reach the
// host with. What such a dialer presents is out of the SDK's sight; scoping a
// client certificate it presents is the process's own call.
func newStorageTransport() http.RoundTripper {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.DisableCompression = true
	if t.TLSClientConfig != nil {
		t.TLSClientConfig.Certificates = nil
		t.TLSClientConfig.GetClientCertificate = nil
		t.TLSClientConfig.ClientSessionCache = nil
	}
	return t
}

func (c *Client) storageStallLimit() time.Duration {
	if c.storageStall > 0 {
		return c.storageStall
	}
	return storageStallTimeout
}

func (c *Client) storageRoundTripper() http.RoundTripper {
	if c.storageTransport != nil {
		return c.storageTransport
	}
	return defaultStorageTransport()
}

// storageRetryable reports whether the storage PUT resends on status.
func storageRetryable(status int) bool {
	switch status {
	case http.StatusTooManyRequests, http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return true
	}
	return false
}

// putToStorage sends the file to the direct upload's URL. It calls the
// transport's RoundTrip itself rather than an http.Client: RoundTrip follows no
// redirect, parses no Location, uses no cookie jar and adds no Authorization,
// whatever the URL holds. Each attempt rebuilds the request from the same
// headers and reopens the body from its first byte.
func (c *Client) putToStorage(ctx context.Context, target *url.URL, headers http.Header, body *RequestBody, first io.ReadCloser, size int64, onProgress func(sent, total int64)) error {
	defer func() {
		if first != nil {
			_ = first.Close()
		}
	}()
	origin := describeOrigin(target.String())
	maxAttempts := max(c.httpOpts.MaxRetries, 1)
	if isNoRetry(ctx) {
		maxAttempts = 1
	}
	rt := c.storageRoundTripper()

	for attempt := 1; ; attempt++ {
		c.logger.Debug("upload storage PUT", "origin", origin, "attempt", attempt)
		opening := first
		first = nil
		status, retryAfter, lastSent, err := c.putOnce(ctx, rt, target, headers, body, opening, size, onProgress)
		if err == nil {
			if onProgress != nil && lastSent != size {
				onProgress(size, size)
			}
			return nil
		}
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		var apiErr *Error
		retryable := errors.As(err, &apiErr) && apiErr.Retryable && (status == 0 || storageRetryable(status))
		if !retryable || attempt >= maxAttempts {
			return err
		}
		delay := c.backoffDelay(attempt)
		if retryAfter > 0 {
			delay = time.Duration(retryAfter) * time.Second
		}
		c.logger.Debug("retrying upload storage PUT", "origin", origin, "attempt", attempt, "status", status, "delay", delay)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
	}
}

// putOnce makes one PUT attempt. It returns the status answered (0 when none
// was), the Retry-After in seconds, the last progress it reported (-1 for
// none), and the mapped error, nil on a 2xx.
//
// A 2xx is success: the storage service checks the body itself against the
// Content-Length and Content-MD5 the create fixed (S3 signs both; the Disk
// service compares both), so a body that differs from what was hashed is
// refused there, never stored.
func (c *Client) putOnce(ctx context.Context, rt http.RoundTripper, target *url.URL, headers http.Header, body *RequestBody, opening io.ReadCloser, size int64, onProgress func(sent, total int64)) (status, retryAfter int, lastSent int64, err error) {
	// The transport may go on reading a body after RoundTrip returns (a
	// failure, an answer before the body is whole); progress from this
	// attempt stops when it does, so a resend's reports start from zero and
	// nothing reports after Upload returns.
	var active atomic.Bool
	var last atomic.Int64
	last.Store(-1)
	active.Store(true)
	defer active.Store(false)
	// This attempt's source failure, read only when the attempt failed.
	var failed atomic.Pointer[sourceFailure]
	// Fails the attempt when no bytes move for the stall bound, in any phase.
	hop, watchdog := startStallWatchdog(ctx, c.storageStallLimit(), storageConnectTimeout)
	defer watchdog.stop()
	open := func() (io.ReadCloser, error) {
		rc := opening
		opening = nil
		if rc == nil {
			var err error
			// Opening the source is the caller's time, not the
			// transport's: a slow open (a network file system, a stream
			// factory) is not a stall.
			watchdog.pause()
			rc, err = body.Reader()
			watchdog.resume(false)
			if err != nil {
				// Recorded like a failed read: net/http calls GetBody
				// inside RoundTrip (rewinding on a stale pooled
				// connection), and its error escapes RoundTrip as if the
				// network had failed.
				failed.CompareAndSwap(nil, &sourceFailure{err: err})
				return nil, err
			}
		}
		rc = &exactReader{rc: rc, remaining: size, failed: &failed}
		if onProgress != nil {
			rc = &progressReader{rc: rc, total: size, report: func(sent, total int64) {
				if active.Load() {
					last.Store(sent)
					onProgress(sent, total)
				}
			}}
		}
		return &stallSource{rc: rc, w: watchdog}, nil
	}
	trace := &httptrace.ClientTrace{
		GotConn: func(httptrace.GotConnInfo) { watchdog.enter(phaseSending) },
		// A failed write stays in the sending phase, so its timeout is
		// named "sending the file", not a wait for the answer.
		WroteRequest: func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				watchdog.enter(phaseAwaiting)
			}
		},
	}

	u := *target
	req, err := http.NewRequestWithContext(httptrace.WithClientTrace(hop, trace), http.MethodPut, "", nil)
	if err != nil {
		return 0, 0, -1, errors.New("fizzy: failed to build the upload request")
	}
	req.URL = &u
	req.Host = u.Host
	req.Header = make(http.Header, len(headers)+1)
	req.Header.Set("User-Agent", c.userAgent)
	for name, values := range headers {
		req.Header[name] = append([]string(nil), values...)
	}
	req.ContentLength = size
	if size == 0 {
		req.Body = http.NoBody
	} else {
		rc, err := open()
		if err != nil {
			return 0, 0, -1, sourceError(err)
		}
		req.Body = rc
		req.GetBody = open
	}

	resp, err := rt.RoundTrip(req)
	active.Store(false)
	lastSent = last.Load()
	if err != nil {
		if ctx.Err() != nil {
			return 0, 0, lastSent, ctx.Err()
		}
		// Not the network's doing, and a resend would read it again,
		// however the transport wrapped it.
		if f := failed.Load(); f != nil {
			return 0, 0, lastSent, f.usageError()
		}
		// The transport's text can carry the URL; only its classification
		// survives.
		stand, _ := classifyFailure(err)
		// A stall is checked before the transport's error, which reads as a
		// cancellation: the watchdog ended the attempt through its context.
		// A bound of the transport's own (dial, TLS, proxy CONNECT) is named
		// the same way, rather than as the deadline the caller didn't set.
		timeout := stalled(hop)
		if timeout == nil && (stand.timeout || errors.Is(err, context.DeadlineExceeded)) {
			timeout = &storageTimeoutError{phase: watchdog.current()}
		}
		if timeout != nil {
			return 0, 0, lastSent, &Error{
				Code:      CodeNetwork,
				Message:   "Network timeout",
				Hint:      "The upload to " + describeOrigin(u.String()) + " " + timeout.Error(),
				Retryable: true,
				Cause:     timeout,
			}
		}
		return 0, 0, lastSent, &Error{
			Code:      CodeNetwork,
			Message:   "Network error",
			Hint:      "The upload to " + describeOrigin(u.String()) + " failed in transit",
			Retryable: true,
			Cause:     stand,
		}
	}
	// The body is never read into the error: a storage service's error
	// document can restate the signed request. It is drained under the
	// watchdog; a stall here ends the drain, not the answer the status gave.
	// A 101 hands over the connection itself, which no context reaches, so
	// it isn't read. A stall in the drain ends it and the status stands: the
	// answer is the status, and a 2xx means storage has the file.
	watchdog.enter(phaseReceiving)
	if resp.StatusCode != http.StatusSwitchingProtocols {
		_, _ = io.Copy(io.Discard, io.LimitReader(&stallAnswer{r: resp.Body, w: watchdog}, MaxErrorBodyBytes))
	}
	_ = resp.Body.Close()

	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return resp.StatusCode, 0, lastSent, nil
	}
	if f := failed.Load(); f != nil {
		return resp.StatusCode, 0, lastSent, f.usageError()
	}
	return resp.StatusCode, parseRetryAfter(resp.Header.Get("Retry-After")), lastSent, storageStatusError(resp.StatusCode, resp.Header.Get("X-Request-Id"))
}

// sourceFailure is why one attempt's body failed: the source ended before
// the size it was hashed at (short), or a read of it failed (err).
type sourceFailure struct {
	short bool
	err   error
}

func (f *sourceFailure) usageError() error {
	if f.short {
		return ErrUsage("the upload's source changed after it was hashed; its bytes must stay the same until Upload returns")
	}
	return sourceError(f.err)
}

var errSourceShort = errors.New("fizzy: upload source ended before the size it was hashed at")

// exactReader hands over at most remaining bytes of rc, then EOF: a longer
// source is cut at the hashed size, whose bytes storage checks. A source that
// ends early, or a read that fails, fails the body and is recorded for the
// attempt.
type exactReader struct {
	rc        io.ReadCloser
	remaining int64
	failed    *atomic.Pointer[sourceFailure]
}

func (r *exactReader) Read(p []byte) (int, error) {
	if r.remaining <= 0 {
		return 0, io.EOF
	}
	if int64(len(p)) > r.remaining {
		p = p[:r.remaining]
	}
	n, err := r.rc.Read(p)
	r.remaining -= int64(n)
	switch {
	case err == nil:
		return n, nil
	case errors.Is(err, io.EOF) && r.remaining == 0:
		return n, io.EOF
	case errors.Is(err, io.EOF):
		r.failed.CompareAndSwap(nil, &sourceFailure{short: true, err: errSourceShort})
		return n, errSourceShort
	default:
		r.failed.CompareAndSwap(nil, &sourceFailure{err: err})
		return n, err
	}
}

func (r *exactReader) Close() error { return r.rc.Close() }

// storageStatusError maps a refused storage PUT with the SDK's status-to-code
// mapping, a message that names no URL, and the upload hints.
func storageStatusError(status int, requestID string) *Error {
	e := &Error{Code: CodeAPI, HTTPStatus: status, RequestID: requestID,
		Message: fmt.Sprintf("The storage service refused the upload (HTTP %d)", status)}
	switch {
	case status >= 300 && status < 400:
		e.Message = fmt.Sprintf("The storage service answered the upload with a redirect (HTTP %d), which is not followed", status)
	case status == http.StatusUnauthorized:
		e.Code = CodeAuth
	case status == http.StatusForbidden:
		e.Code = CodeForbidden
		e.Hint = uploadForbiddenHint
	case status == http.StatusNotFound:
		e.Code = CodeNotFound
		e.Hint = uploadNotFoundHint
	case status == http.StatusUnprocessableEntity:
		e.Code = CodeValidation
		e.Hint = uploadMismatchHint
	case status == http.StatusTooManyRequests:
		e.Code = CodeRateLimit
		e.Retryable = true
	case storageRetryable(status):
		e.Retryable = true
	}
	return e
}

// contentTypeForFilename is the MIME type filename's extension names, without
// parameters, else application/octet-stream.
func contentTypeForFilename(filename string) string {
	if t := mime.TypeByExtension(filepath.Ext(filename)); t != "" {
		if mediaType, _, err := mime.ParseMediaType(t); err == nil {
			return mediaType
		}
	}
	return "application/octet-stream"
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func firstPositive(a, b int64) int64 {
	if a > 0 {
		return a
	}
	return b
}
