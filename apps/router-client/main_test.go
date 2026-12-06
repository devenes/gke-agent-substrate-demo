package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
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

func TestResolveActorsAndEmptySummary(t *testing.T) {
	fromCSV := resolveActors("alpha, beta , ,gamma", "ignored", 5)
	if !slices.Equal(fromCSV, []string{"alpha", "beta", "gamma"}) {
		t.Fatalf("unexpected CSV actors: %v", fromCSV)
	}
	generated := resolveActors("", "lab3-agent", 3)
	if !slices.Equal(generated, []string{"lab3-agent-01", "lab3-agent-02", "lab3-agent-03"}) {
		t.Fatalf("unexpected generated actors: %v", generated)
	}
	empty := summarize("single", nil)
	if empty.Total != 0 || empty.P50Ms != 0 || empty.MaxMs != 0 {
		t.Fatalf("unexpected empty summary: %+v", empty)
	}
}

func TestBuildMTLSClientHandshake(t *testing.T) {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test-substrate-ca"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})

	signLeaf := func(serial int64, cn string, extUsage x509.ExtKeyUsage, ips []net.IP) (tls.Certificate, []byte) {
		key, genErr := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if genErr != nil {
			t.Fatal(genErr)
		}
		tmpl := &x509.Certificate{
			SerialNumber: big.NewInt(serial),
			Subject:      pkix.Name{CommonName: cn},
			NotBefore:    time.Now().Add(-time.Hour),
			NotAfter:     time.Now().Add(time.Hour),
			KeyUsage:     x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{extUsage},
			IPAddresses:  ips,
		}
		leafDER, createErr := x509.CreateCertificate(rand.Reader, tmpl, caCert, &key.PublicKey, caKey)
		if createErr != nil {
			t.Fatal(createErr)
		}
		keyDER, marshalErr := x509.MarshalECPrivateKey(key)
		if marshalErr != nil {
			t.Fatal(marshalErr)
		}
		keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
		certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})
		tlsCert, pairErr := tls.X509KeyPair(certPEM, keyPEM)
		if pairErr != nil {
			t.Fatal(pairErr)
		}
		return tlsCert, append(keyPEM, certPEM...)
	}

	serverCert, _ := signLeaf(2, "atenet-router", x509.ExtKeyUsageServerAuth, []net.IP{net.ParseIP("127.0.0.1")})
	_, clientCombinedPEM := signLeaf(3, "router-client", x509.ExtKeyUsageClientAuth, nil)

	caPool := x509.NewCertPool()
	caPool.AddCert(caCert)

	var seenCN string
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
			seenCN = r.TLS.PeerCertificates[0].Subject.CommonName
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"mtls":"ok"}`))
	}))
	srv.TLS = &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{serverCert},
		ClientCAs:    caPool,
		ClientAuth:   tls.RequireAndVerifyClientCert,
	}
	srv.StartTLS()
	defer srv.Close()

	dir := t.TempDir()
	caFile := filepath.Join(dir, "router-ca.pem")
	bundleFile := filepath.Join(dir, "credential-bundle.pem")
	if err := os.WriteFile(caFile, caPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bundleFile, clientCombinedPEM, 0o600); err != nil {
		t.Fatal(err)
	}

	client, err := buildMTLSClient(caFile, bundleFile, 5*time.Second, false)
	if err != nil {
		t.Fatalf("buildMTLSClient failed: %v", err)
	}
	res := invokeActor(context.Background(), client, srv.URL, "tenant-alpha", "agent-01", http.MethodGet, "/state", "")
	if res.Error != "" || res.StatusCode != http.StatusOK {
		t.Fatalf("mTLS call failed: %+v", res)
	}
	if seenCN != "router-client" {
		t.Fatalf("expected peer client cert CN router-client, got %q", seenCN)
	}
}
