package fizzy

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"os"
)

// RequestBody is a request body an executor sends: bytes, a file or a stream
// factory, so a large body is never held in memory and its progress reaches
// the caller (README, "Request executor"). Every Fizzy operation sends a JSON
// body, which reaches an executor as bytes; the other sources are for a
// request an app builds by hand and for the executor conformance suite's
// streaming case.
//
// Exactly one source is set: Bytes, Path or Open. Build one with BytesBody,
// FileBody or StreamBody.
type RequestBody struct {
	// ContentType is the body's media type.
	ContentType string
	// Length is the body's size in bytes when known. Zero or negative means
	// unknown, and the body is then sent chunked; a Bytes source is always
	// its own length.
	Length int64
	// Bytes is an in-memory source.
	Bytes []byte
	// Path is a file source, opened afresh for each send.
	Path string
	// Open is a stream source. It may be called again for a resend (a retry
	// attempt, or a 307/308 redirect: net/http reopens the body for the hop
	// before the SDK refuses it, and what it reopened is closed, by the SDK
	// for a write's redirect and by net/http for a usage refusal), and must
	// then yield the same bytes from the start. Close may be called more than
	// once on a stream (net/http does so after a redirect).
	Open func() (io.ReadCloser, error)
	// OnProgress, when set, is told how many bytes have been read for the
	// send in progress, and the total when known (-1 otherwise). A resend
	// starts again from zero. Whoever sends the body reports it: the default
	// executor, and an app executor that reads the body through Reader.
	OnProgress func(sent, total int64)
}

// BytesBody returns a RequestBody over b.
func BytesBody(contentType string, b []byte) *RequestBody {
	if b == nil {
		b = []byte{} // nil is zero bytes, still a Bytes source
	}
	return &RequestBody{ContentType: contentType, Bytes: b, Length: int64(len(b))}
}

// FileBody returns a RequestBody that streams the file at path, opened afresh
// for each send. Its length is the file's size when FileBody runs.
func FileBody(contentType, path string) (*RequestBody, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if info.IsDir() {
		return nil, ErrUsage("request body path is a directory")
	}
	return &RequestBody{ContentType: contentType, Path: path, Length: info.Size()}, nil
}

// StreamBody returns a RequestBody whose bytes come from open, called once per
// send. length is the size in bytes, or zero or negative when unknown.
func StreamBody(contentType string, length int64, open func() (io.ReadCloser, error)) *RequestBody {
	return &RequestBody{ContentType: contentType, Length: length, Open: open}
}

// ContentLength returns the body's length in bytes, or -1 when unknown.
func (b *RequestBody) ContentLength() int64 {
	switch {
	case b == nil:
		return 0
	case b.Bytes != nil:
		return int64(len(b.Bytes))
	case b.Length > 0:
		return b.Length
	}
	return -1
}

// Reader opens the body from its start for one send. When OnProgress is set,
// reading the returned stream reports progress. The caller closes it.
func (b *RequestBody) Reader() (io.ReadCloser, error) {
	var rc io.ReadCloser
	switch {
	case b == nil:
		return http.NoBody, nil
	case b.Bytes != nil:
		rc = io.NopCloser(bytes.NewReader(b.Bytes))
	case b.Path != "":
		f, err := os.Open(b.Path)
		if err != nil {
			return nil, err
		}
		rc = f
	case b.Open != nil:
		s, err := b.Open()
		if err != nil {
			return nil, err
		}
		if s == nil {
			return nil, errors.New("fizzy: request body Open returned no stream")
		}
		rc = s
	default:
		return nil, ErrUsage("request body has no source: set Bytes, Path or Open")
	}
	if b.OnProgress != nil {
		rc = &progressReader{rc: rc, total: b.ContentLength(), report: b.OnProgress}
	}
	return rc, nil
}

// progressReader counts the bytes read through it and reports each read.
type progressReader struct {
	rc     io.ReadCloser
	sent   int64
	total  int64
	report func(sent, total int64)
}

func (p *progressReader) Read(buf []byte) (int, error) {
	n, err := p.rc.Read(buf)
	if n > 0 {
		p.sent += int64(n)
		p.report(p.sent, p.total)
	}
	return n, err
}

func (p *progressReader) Close() error { return p.rc.Close() }
