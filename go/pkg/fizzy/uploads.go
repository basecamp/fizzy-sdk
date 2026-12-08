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
// and again for each resend; it is never held in memory. Every attempt is
// hashed as it is sent, and its last byte withheld unless its length and MD5
// match the create's: a source that changed is a usage error, never resent and
// never stored. The source is not modified.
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
	target, headers, err := validateDirectUpload(created)
	if err != nil {
		return nil, err
	}

	c := s.client.parent
	firstPut := first
	first = nil // putToStorage owns it now
	if err := c.putToStorage(ctx, target, headers, &body, firstPut, size, checksum, onProgress); err != nil {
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
// only where the client's base-URL policy allows it (localhost), and carries no
// userinfo (else a usage error naming at most its origin), and the headers are
// ones net/http can send (else an api_error).
func validateDirectUpload(d *generated.DirectUpload) (*url.URL, http.Header, error) {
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
	case u.Scheme == "http" && isLocalhost(raw):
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

// defaultStorageTransport is the transport every client's storage PUT goes through
// unless the client has its own (a test seam): a clone of the SDK's default
// transport, never WithTransport's or WithHTTPClient's, since a caller's
// transport may add a credential to every request it sends. It asks for no
// compression, so the PUT carries no header the direct upload didn't name
// beyond Content-Length and User-Agent.
var defaultStorageTransport = sync.OnceValue(func() http.RoundTripper {
	t := newDefaultTransport().(*http.Transport)
	t.DisableCompression = true
	return t
})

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
func (c *Client) putToStorage(ctx context.Context, target *url.URL, headers http.Header, body *RequestBody, first io.ReadCloser, size int64, checksum string, onProgress func(sent, total int64)) error {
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
		status, retryAfter, lastSent, err := c.putOnce(ctx, rt, target, headers, body, opening, size, checksum, onProgress)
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
func (c *Client) putOnce(ctx context.Context, rt http.RoundTripper, target *url.URL, headers http.Header, body *RequestBody, opening io.ReadCloser, size int64, checksum string, onProgress func(sent, total int64)) (status, retryAfter int, lastSent int64, err error) {
	// The transport may go on reading a body after RoundTrip returns (an
	// early answer, a failure); progress from this attempt stops when it
	// does, so a resend's reports start from zero and nothing reports after
	// Upload returns.
	var active, changed, verified atomic.Bool
	var last atomic.Int64
	last.Store(-1)
	active.Store(true)
	defer active.Store(false)
	var sourceErr atomic.Pointer[error]
	open := func() (io.ReadCloser, error) {
		rc := opening
		opening = nil
		if rc == nil {
			var err error
			if rc, err = body.Reader(); err != nil {
				return nil, err
			}
		}
		rc = &verifyingReader{rc: rc, size: size, want: checksum, h: newContentMD5(), changed: &changed, verified: &verified, sourceErr: &sourceErr}
		if onProgress == nil {
			return rc, nil
		}
		return &progressReader{rc: rc, total: size, report: func(sent, total int64) {
			if active.Load() {
				last.Store(sent)
				onProgress(sent, total)
			}
		}}, nil
	}

	u := *target
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, "", nil)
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
		if changed.Load() {
			// Not the network's doing, and a resend would read it again. Its
			// last byte was withheld, so storage never had it whole.
			return 0, 0, lastSent, ErrUsage("the upload's source changed after it was hashed; its bytes must stay the same until Upload returns")
		}
		if p := sourceErr.Load(); p != nil {
			return 0, 0, lastSent, sourceError(*p)
		}
		// The transport's text can carry the URL; only its classification
		// survives.
		stand, _ := classifyFailure(err)
		return 0, 0, lastSent, &Error{
			Code:      CodeNetwork,
			Message:   "Network error",
			Hint:      "The upload to " + describeOrigin(u.String()) + " failed in transit",
			Retryable: true,
			Cause:     stand,
		}
	}
	// The body is never read into the error: a storage service's error
	// document can restate the signed request.
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, MaxErrorBodyBytes))
	_ = resp.Body.Close()

	// An answer can arrive before the body is whole: the transport returns it
	// as soon as it comes and goes on writing. So the body's verdict is read
	// after every answer, not only after a failure, and wins over it.
	if changed.Load() {
		return resp.StatusCode, 0, lastSent, ErrUsage("the upload's source changed after it was hashed; its bytes must stay the same until Upload returns")
	}
	if p := sourceErr.Load(); p != nil {
		return resp.StatusCode, 0, lastSent, sourceError(*p)
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		if size > 0 && !verified.Load() {
			// Storage answered before the body passed its length and MD5
			// check (marked before its last byte goes), so nothing says it
			// holds the file. Not resent: the next attempt could be answered
			// the same way.
			return resp.StatusCode, 0, lastSent, &Error{Code: CodeAPI, HTTPStatus: resp.StatusCode,
				Message: fmt.Sprintf("The storage service answered the upload (HTTP %d) before the whole file was sent", resp.StatusCode),
				Hint:    "Start a new upload."}
		}
		return resp.StatusCode, 0, lastSent, nil
	}
	return resp.StatusCode, parseRetryAfter(resp.Header.Get("Retry-After")), lastSent, storageStatusError(resp.StatusCode, resp.Header.Get("X-Request-Id"))
}

// verifyingReader sends one PUT attempt's body, hashing it as it goes, and
// holds back its last byte until the source has ended at exactly size bytes
// with the create's MD5, marking the attempt verified just before it hands
// that byte over: a 2xx counts only once it is. A source that yields more,
// fewer or other bytes fails the body there, so storage never receives the attempt whole: the Disk service
// would otherwise write it over a file already stored before its checksum
// check refused it. It records which failure it was, for putOnce to report.
type verifyingReader struct {
	rc        io.ReadCloser
	size      int64
	want      string
	h         *contentMD5
	done      bool
	changed   *atomic.Bool
	verified  *atomic.Bool // set before the last byte is handed over
	sourceErr *atomic.Pointer[error]
}

func (v *verifyingReader) Read(p []byte) (int, error) {
	if v.done {
		return 0, io.EOF
	}
	if len(p) == 0 {
		return 0, nil
	}
	if remaining := v.size - v.h.Len(); remaining > 1 {
		p = p[:min(int64(len(p)), remaining-1)]
		n, err := v.rc.Read(p)
		_, _ = v.h.Write(p[:n])
		switch {
		case errors.Is(err, io.EOF):
			return n, v.fail() // fewer bytes than were hashed
		case err != nil:
			return n, v.readFailed(err)
		}
		return n, nil
	}
	// The last byte: read it, then make sure the source ends there and the
	// whole matches before handing it over.
	var last, extra [1]byte
	if _, err := io.ReadFull(v.rc, last[:]); err != nil {
		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return 0, v.fail()
		}
		return 0, v.readFailed(err)
	}
	n, err := io.ReadFull(v.rc, extra[:])
	switch {
	case n > 0:
		return 0, v.fail() // more bytes than were hashed
	case !errors.Is(err, io.EOF):
		return 0, v.readFailed(err)
	}
	_, _ = v.h.Write(last[:])
	if v.h.Sum() != v.want {
		return 0, v.fail() // other bytes than were hashed
	}
	v.done = true
	v.verified.Store(true)
	p[0] = last[0]
	return 1, nil
}

var errSourceChanged = errors.New("fizzy: upload source changed after it was hashed")

func (v *verifyingReader) fail() error {
	v.changed.Store(true)
	return errSourceChanged
}

func (v *verifyingReader) readFailed(err error) error {
	v.sourceErr.CompareAndSwap(nil, &err)
	return err
}

func (v *verifyingReader) Close() error { return v.rc.Close() }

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
