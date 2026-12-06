package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestParseCombinedPEM(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "router-client-test"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyBytes, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}

	// Private key first, followed by certificate, matching PodCertificate bundle order.
	bundle := append(
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyBytes}),
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})...,
	)

	cert, err := parseCombinedPEM(bundle)
	if err != nil {
		t.Fatalf("parseCombinedPEM failed: %v", err)
	}
	if len(cert.Certificate) != 1 {
		t.Fatalf("expected 1 certificate, got %d", len(cert.Certificate))
	}
}

func TestInvokeActorAndSummarize(t *testing.T) {
	var seenHeader string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenHeader = r.Header.Get("ate-target-actor")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer srv.Close()

	res := invokeActor(context.Background(), srv.Client(), srv.URL, "tenant-alpha", "agent-01", http.MethodPost, "/step", `{"note":"hi"}`)
	if res.StatusCode != http.StatusOK || res.Error != "" {
		t.Fatalf("unexpected call result: %+v", res)
	}
	if seenHeader != "tenant-alpha/agent-01" {
		t.Fatalf("expected ate-target-actor header tenant-alpha/agent-01, got %q", seenHeader)
	}

	rep := summarize("multiplex", []CallResult{
		{Actor: "a/1", StatusCode: 200, DurationMs: 100},
		{Actor: "a/2", StatusCode: 200, DurationMs: 250},
		{Actor: "a/3", StatusCode: 503, DurationMs: 5000},
	})
	if rep.Succeeded != 2 || rep.Failed != 1 || rep.MaxMs != 5000 || rep.StatusCodes[503] != 1 {
		t.Fatalf("unexpected summary: %+v", rep)
	}
}
