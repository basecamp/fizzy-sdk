package fizzy

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// directUploadResponse is what Rails' DirectUploadsController renders: the
// blob with its signed_id, ActionText's attachable_sgid, and the storage
// service's upload headers keyed by HTTP header name.
const directUploadResponse = `{"id":"blob-1","key":"k1","filename":"a.png","content_type":"image/png","byte_size":3,"checksum":"rL0Y20zC+Fzt72VPzMSk2A==","direct_upload":{"url":"https://storage.example.com/upload","headers":{"Content-Type":"image/png","Content-MD5":"rL0Y20zC+Fzt72VPzMSk2A==","Content-Disposition":"inline; filename=\"a.png\"","x-amz-meta-custom_key":"v1"}},"signed_id":"signed-123","attachable_sgid":"sgid-456"}`

// TestCreateDirectUploadWireShape pins both halves of the wire contract:
// Rails reads the file's fields from under "blob" (params.expect(blob: [...])),
// and the PUT to storage must send every header the response names, verbatim.
func TestCreateDirectUploadWireShape(t *testing.T) {
	var sent map[string]any
	var path string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.Path
		raw, _ := io.ReadAll(r.Body)
		if err := json.Unmarshal(raw, &sent); err != nil {
			t.Errorf("request body is not JSON: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(directUploadResponse))
	}))
	defer server.Close()

	client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"})
	upload, _, err := client.ForAccount("999").Uploads().CreateDirectUpload(context.Background(), &generated.CreateDirectUploadRequest{
		Blob: generated.DirectUploadBlob{
			Filename:    "a.png",
			ContentType: "image/png",
			ByteSize:    3,
			Checksum:    "rL0Y20zC+Fzt72VPzMSk2A==",
		},
	})
	if err != nil {
		t.Fatalf("CreateDirectUpload: %v", err)
	}

	if path != "/999/rails/active_storage/direct_uploads" {
		t.Errorf("path = %q", path)
	}
	wantBody := map[string]any{"blob": map[string]any{
		"filename":     "a.png",
		"content_type": "image/png",
		"byte_size":    float64(3),
		"checksum":     "rL0Y20zC+Fzt72VPzMSk2A==",
	}}
	if !reflect.DeepEqual(sent, wantBody) {
		t.Errorf("request body = %v, want %v", sent, wantBody)
	}

	if upload.SignedId != "signed-123" {
		t.Errorf("SignedId = %q", upload.SignedId)
	}
	if upload.AttachableSgid != "sgid-456" {
		t.Errorf("AttachableSgid = %q", upload.AttachableSgid)
	}
	wantHeaders := generated.StringMap{
		"Content-Type":          "image/png",
		"Content-MD5":           "rL0Y20zC+Fzt72VPzMSk2A==",
		"Content-Disposition":   `inline; filename="a.png"`,
		"x-amz-meta-custom_key": "v1",
	}
	if !reflect.DeepEqual(upload.DirectUpload.Headers, wantHeaders) {
		t.Errorf("headers = %v, want %v", upload.DirectUpload.Headers, wantHeaders)
	}
	if upload.DirectUpload.Url != "https://storage.example.com/upload" {
		t.Errorf("Url = %q", upload.DirectUpload.Url)
	}
}
