package fizzy

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

// A TLS client certificate the process set on http.DefaultTransport, for its
// own peers, is never presented to the storage host: the storage PUT's
// transport clones the default without it, and leaves the default as it was.
func TestStorageTransport_PresentsNoClientCertificateFromTheDefault(t *testing.T) {
	var presented atomic.Int32
	storage := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
			presented.Add(1)
		}
		w.WriteHeader(http.StatusOK)
	}))
	storage.TLS = &tls.Config{ClientAuth: tls.RequestClientCert}
	storage.StartTLS()
	defer storage.Close()

	roots := x509.NewCertPool()
	roots.AddCert(storage.Certificate())
	clientCert := storage.TLS.Certificates[0]
	getCert := func(*tls.CertificateRequestInfo) (*tls.Certificate, error) { return &clientCert, nil }

	dt := http.DefaultTransport.(*http.Transport)
	saved := dt.TLSClientConfig
	dt.TLSClientConfig = &tls.Config{
		RootCAs:              roots,
		Certificates:         []tls.Certificate{clientCert},
		GetClientCertificate: getCert,
		ClientSessionCache:   tls.NewLRUClientSessionCache(4),
	}
	defer func() { dt.TLSClientConfig = saved }()

	// The process default does present it: the probe can see a certificate.
	req, _ := http.NewRequestWithContext(context.Background(), http.MethodPut, storage.URL+"/upload", http.NoBody)
	resp, err := dt.Clone().RoundTrip(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if presented.Load() != 1 {
		t.Fatalf("probe: the default transport presented %d certificate(s), want 1", presented.Load())
	}

	req, _ = http.NewRequestWithContext(context.Background(), http.MethodPut, storage.URL+"/upload", http.NoBody)
	resp, err = newStorageTransport().RoundTrip(req)
	if err != nil {
		t.Fatalf("the storage transport should still trust what the default trusts: %v", err)
	}
	_ = resp.Body.Close()
	if presented.Load() != 1 {
		t.Fatal("the storage transport presented the default transport's client certificate")
	}
	if c := dt.TLSClientConfig; len(c.Certificates) != 1 || c.GetClientCertificate == nil || c.ClientSessionCache == nil {
		t.Fatal("the storage transport modified http.DefaultTransport's TLS config")
	}
}
