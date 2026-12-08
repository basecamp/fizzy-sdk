package fizzy

import (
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
//   - No 24-hour window and no 507 hint: the URL lasts Active Storage's
//     service_urls_expire_in, five minutes by default.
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
	uploadForbiddenHint = "The storage service refused the upload: its URL lasts five minutes from the create, and only for the size, type and checksum it was made for. Start a new upload."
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
// read once for the Content-MD5 Active Storage requires at create, and again
// for each PUT attempt; it is never held in memory. The source is not modified.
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
// purges on its own. The URL lasts five minutes from the create.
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
			return nil, err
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
			return nil, &Error{Code: CodeAPI, Message: "direct upload response is not a direct upload object", HTTPStatus: resp.StatusCode, Cause: err}
		}
		return nil, err
	}
	target, headers, err := validateDirectUpload(created)
	if err != nil {
		return nil, err
	}

	c := s.client.parent
	if err := c.putToStorage(ctx, target, headers, &body, size, onProgress); err != nil {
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
		return "", err
	}
	defer func() { _ = rc.Close() }()
	h := newContentMD5()
	if _, err := io.Copy(h, rc); err != nil {
		return "", err
	}
	if h.Len() != size {
		return "", ErrUsage(fmt.Sprintf("the upload source yielded %d bytes, not the %d it was measured at", h.Len(), size))
	}
	return h.Sum(), nil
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
func (c *Client) putToStorage(ctx context.Context, target *url.URL, headers http.Header, body *RequestBody, size int64, onProgress func(sent, total int64)) error {
	origin := describeOrigin(target.String())
	maxAttempts := max(c.httpOpts.MaxRetries, 1)
	if isNoRetry(ctx) {
		maxAttempts = 1
	}
	rt := c.storageRoundTripper()

	for attempt := 1; ; attempt++ {
		c.logger.Debug("upload storage PUT", "origin", origin, "attempt", attempt)
		status, retryAfter, lastSent, err := c.putOnce(ctx, rt, target, headers, body, size, onProgress)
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
func (c *Client) putOnce(ctx context.Context, rt http.RoundTripper, target *url.URL, headers http.Header, body *RequestBody, size int64, onProgress func(sent, total int64)) (status, retryAfter int, lastSent int64, err error) {
	// The transport may go on reading a body after RoundTrip returns (an
	// early answer, a failure); progress from this attempt stops when it
	// does, so a resend's reports start from zero and nothing reports after
	// Upload returns.
	var active, changed atomic.Bool
	var last atomic.Int64
	last.Store(-1)
	active.Store(true)
	defer active.Store(false)
	open := func() (io.ReadCloser, error) {
		rc, err := body.Reader()
		if err != nil {
			return rc, err
		}
		rc = &sizeGuard{rc: rc, size: size, changed: &changed}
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
			return 0, 0, -1, err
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
			// Not the network's doing, and a resend would read it again.
			return 0, 0, lastSent, ErrUsage("the upload's source changed length after it was hashed; its bytes must stay the same until Upload returns")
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

	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return resp.StatusCode, 0, lastSent, nil
	}
	return resp.StatusCode, parseRetryAfter(resp.Header.Get("Retry-After")), lastSent, storageStatusError(resp.StatusCode, resp.Header.Get("X-Request-Id"))
}

// errSourceChanged is a sizeGuard's read error.
var errSourceChanged = errors.New("fizzy: upload source changed length after it was hashed")

// sizeGuard fails a read once its source yields more or fewer bytes than were
// hashed, and records that it did, so a source that changed is reported as
// such, not as a network error that every retry repeats.
type sizeGuard struct {
	rc      io.ReadCloser
	size    int64
	n       int64
	changed *atomic.Bool
}

func (g *sizeGuard) Read(p []byte) (int, error) {
	n, err := g.rc.Read(p)
	g.n += int64(n)
	if g.n > g.size || (errors.Is(err, io.EOF) && g.n != g.size) {
		g.changed.Store(true)
		return n, errSourceChanged
	}
	return n, err
}

func (g *sizeGuard) Close() error { return g.rc.Close() }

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
