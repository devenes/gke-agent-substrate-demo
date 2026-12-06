package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

type CallResult struct {
	Actor      string `json:"actor"`
	StatusCode int    `json:"status_code"`
	DurationMs int64  `json:"duration_ms"`
	Body       string `json:"body,omitempty"`
	Error      string `json:"error,omitempty"`
}

type SummaryReport struct {
	Mode        string         `json:"mode"`
	Total       int            `json:"total"`
	Succeeded   int            `json:"succeeded"`
	Failed      int            `json:"failed"`
	StatusCodes map[int]int    `json:"status_codes"`
	P50Ms       int64          `json:"p50_ms"`
	P95Ms       int64          `json:"p95_ms"`
	MaxMs       int64          `json:"max_ms"`
	Results     []CallResult   `json:"results"`
}

// loadPodCertBundle loads a single PEM file containing both the private key
// and certificate chain, which matches the format produced by Kubernetes
// podCertificate projected volumes.
func loadPodCertBundle(bundlePath string) (tls.Certificate, error) {
	raw, err := os.ReadFile(bundlePath)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("read cert bundle %s: %w", bundlePath, err)
	}
	return parseCombinedPEM(raw)
}

func parseCombinedPEM(raw []byte) (tls.Certificate, error) {
	var certPEM []byte
	var keyPEM []byte

	rest := raw
	for {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			break
		}
		if strings.Contains(block.Type, "PRIVATE KEY") {
			keyPEM = append(keyPEM, pem.EncodeToMemory(block)...)
		} else if block.Type == "CERTIFICATE" {
			certPEM = append(certPEM, pem.EncodeToMemory(block)...)
		}
	}
	if len(certPEM) == 0 || len(keyPEM) == 0 {
		return tls.Certificate{}, fmt.Errorf("combined PEM bundle must contain both CERTIFICATE and PRIVATE KEY blocks")
	}
	return tls.X509KeyPair(certPEM, keyPEM)
}

func buildMTLSClient(caFile, certBundle string, timeout time.Duration, insecurePlain bool) (*http.Client, error) {
	if insecurePlain {
		return &http.Client{Timeout: timeout}, nil
	}

	caBytes, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("read CA bundle %s: %w", caFile, err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caBytes) {
		return nil, fmt.Errorf("no valid CA certificates found in %s", caFile)
	}

	// Verify the bundle can be parsed right away, then reload per handshake so
	// rotated PodCertificate files take effect without restarting the pod.
	if _, err := loadPodCertBundle(certBundle); err != nil {
		return nil, err
	}

	tlsCfg := &tls.Config{
		MinVersion: tls.VersionTLS12,
		RootCAs:    pool,
		GetClientCertificate: func(_ *tls.CertificateRequestInfo) (*tls.Certificate, error) {
			cert, loadErr := loadPodCertBundle(certBundle)
			if loadErr != nil {
				return nil, loadErr
			}
			return &cert, nil
		},
	}

	return &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			TLSClientConfig: tlsCfg,
		},
	}, nil
}

func invokeActor(ctx context.Context, client *http.Client, routerURL, atespace, actor, method, reqPath, body string) CallResult {
	target := atespace + "/" + actor
	fullURL := strings.TrimRight(routerURL, "/") + "/" + strings.TrimLeft(reqPath, "/")
	start := time.Now()

	var bodyReader io.Reader
	if body != "" {
		bodyReader = bytes.NewBufferString(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, fullURL, bodyReader)
	if err != nil {
		return CallResult{Actor: target, DurationMs: time.Since(start).Milliseconds(), Error: err.Error()}
	}
	req.Header.Set("ate-target-actor", target)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := client.Do(req)
	if err != nil {
		return CallResult{Actor: target, DurationMs: time.Since(start).Milliseconds(), Error: err.Error()}
	}
	defer resp.Body.Close()

	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	return CallResult{
		Actor:      target,
		StatusCode: resp.StatusCode,
		DurationMs: time.Since(start).Milliseconds(),
		Body:       strings.TrimSpace(string(respBytes)),
	}
}

func summarize(mode string, results []CallResult) SummaryReport {
	report := SummaryReport{
		Mode:        mode,
		Total:       len(results),
		StatusCodes: make(map[int]int),
		Results:     results,
	}
	durations := make([]int64, 0, len(results))
	for _, r := range results {
		durations = append(durations, r.DurationMs)
		if r.StatusCode > 0 {
			report.StatusCodes[r.StatusCode]++
		}
		if r.Error == "" && r.StatusCode >= 200 && r.StatusCode < 300 {
			report.Succeeded++
		} else {
			report.Failed++
		}
	}
	sort.Slice(durations, func(i, j int) bool { return durations[i] < durations[j] })
	if len(durations) > 0 {
		report.P50Ms = durations[(len(durations)-1)*50/100]
		report.P95Ms = durations[(len(durations)-1)*95/100]
		report.MaxMs = durations[len(durations)-1]
	}
	return report
}

func resolveActors(actorsCSV, prefix string, count int) []string {
	if strings.TrimSpace(actorsCSV) != "" {
		parts := strings.Split(actorsCSV, ",")
		out := make([]string, 0, len(parts))
		for _, p := range parts {
			if trimmed := strings.TrimSpace(p); trimmed != "" {
				out = append(out, trimmed)
			}
		}
		return out
	}
	out := make([]string, 0, count)
	for i := 1; i <= count; i++ {
		out = append(out, fmt.Sprintf("%s-%02d", prefix, i))
	}
	return out
}

func main() {
	routerURL := flag.String("router-url", "https://atenet-router.ate-system.svc:443", "Substrate ingress router URL")
	caFile := flag.String("ca-file", "/run/router-client/router-ca.pem", "Path to projected ClusterTrustBundle CA PEM")
	certBundle := flag.String("cert-bundle", "/run/router-client/credential-bundle.pem", "Path to projected PodCertificate PEM bundle")
	insecurePlain := flag.Bool("plain-http", false, "Skip mTLS client certificate loading (for local kubectl ate proxy testing)")
	mode := flag.String("mode", "single", "Run mode: single, multiplex (sequential), or parking (concurrent burst)")
	atespace := flag.String("atespace", "tenant-alpha", "Target actor atespace")
	actorsCSV := flag.String("actors", "", "Comma-separated actor names (overrides --prefix and --count)")
	prefix := flag.String("prefix", "agent", "Actor name prefix when --actors is omitted")
	count := flag.Int("count", 1, "Number of actors when --actors is omitted")
	concurrency := flag.Int("concurrency", 4, "Concurrent requests in parking mode")
	method := flag.String("method", http.MethodPost, "HTTP method")
	reqPath := flag.String("path", "/step", "HTTP request path on actor")
	body := flag.String("body", `{"note":"router-client"}`, "Optional request JSON body")
	timeout := flag.Duration("timeout", 20*time.Second, "Per-request HTTP timeout")
	jsonOut := flag.Bool("json", false, "Print full JSON summary")
	flag.Parse()

	client, err := buildMTLSClient(*caFile, *certBundle, *timeout, *insecurePlain)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}

	actors := resolveActors(*actorsCSV, *prefix, *count)
	if len(actors) == 0 {
		fmt.Fprintln(os.Stderr, "error: no target actors specified")
		os.Exit(1)
	}

	ctx := context.Background()
	results := make([]CallResult, len(actors))

	switch *mode {
	case "single", "multiplex":
		for i, a := range actors {
			results[i] = invokeActor(ctx, client, *routerURL, *atespace, a, *method, *reqPath, *body)
		}
	case "parking":
		sem := make(chan struct{}, max(1, *concurrency))
		var wg sync.WaitGroup
		for i, a := range actors {
			wg.Add(1)
			go func(idx int, actorName string) {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()
				results[idx] = invokeActor(ctx, client, *routerURL, *atespace, actorName, *method, *reqPath, *body)
			}(i, a)
		}
		wg.Wait()
	default:
		fmt.Fprintf(os.Stderr, "error: unsupported mode %q\n", *mode)
		os.Exit(1)
	}

	report := summarize(*mode, results)
	if *jsonOut {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(report)
	} else {
		fmt.Printf("Mode: %s | Total: %d | Succeeded: %d | Failed: %d | P50: %dms | P95: %dms | Max: %dms\n",
			report.Mode, report.Total, report.Succeeded, report.Failed, report.P50Ms, report.P95Ms, report.MaxMs)
		for _, r := range report.Results {
			if r.Error != "" {
				fmt.Printf("  %-28s ERR (%dms) %s\n", r.Actor, r.DurationMs, r.Error)
			} else {
				fmt.Printf("  %-28s HTTP %d (%dms) %s\n", r.Actor, r.StatusCode, r.DurationMs, r.Body)
			}
		}
	}

	if report.Failed > 0 {
		os.Exit(2)
	}
}
