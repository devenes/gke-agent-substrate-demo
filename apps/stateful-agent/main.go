package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type ActorIdentity struct {
	Name     string `json:"name"`
	Atespace string `json:"atespace"`
	UID      string `json:"uid"`
}

type DurableState struct {
	VolumeCount int      `json:"volume_count"`
	Notes       []string `json:"notes"`
}

type StepRequest struct {
	Note string `json:"note"`
}

type StateResponse struct {
	Actor       ActorIdentity `json:"actor"`
	MemoryCount uint64        `json:"memory_count"`
	RootfsCount int           `json:"rootfs_count"`
	VolumeCount int           `json:"volume_count"`
	MemoryNotes []string      `json:"memory_notes"`
	VolumeNotes []string      `json:"volume_notes"`
	Hostname    string        `json:"hostname"`
	PID         int           `json:"pid"`
	StartedAt   string        `json:"started_at"`
}

type HealthResponse struct {
	Status        string        `json:"status"`
	Actor         ActorIdentity `json:"actor"`
	Hostname      string        `json:"hostname"`
	PID           int           `json:"pid"`
	GoVersion     string        `json:"go_version"`
	Arch          string        `json:"arch"`
	KernelVersion string        `json:"kernel_version"`
	StartedAt     string        `json:"started_at"`
}

type EgressFetchRequest struct {
	URL     string            `json:"url"`
	Method  string            `json:"method,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

type EgressFetchResponse struct {
	URL            string              `json:"url"`
	StatusCode     int                 `json:"status_code,omitempty"`
	Headers        map[string][]string `json:"headers,omitempty"`
	Body           string              `json:"body,omitempty"`
	Error          string              `json:"error,omitempty"`
	TrustBundleDir string              `json:"trust_bundle_dir,omitempty"`
	LoadedCAFiles  []string            `json:"loaded_ca_files,omitempty"`
	DurationMs     int64               `json:"duration_ms"`
}

type EnvAuditResponse struct {
	Actor                 ActorIdentity     `json:"actor"`
	SafeEnvVars           map[string]string `json:"safe_env_vars"`
	SuspiciousSecretNames []string          `json:"suspicious_secret_names"`
	TotalEnvCount         int               `json:"total_env_count"`
	ZeroSecretsVerified   bool              `json:"zero_secrets_verified"`
}

type AgentServer struct {
	mu           sync.Mutex
	memoryCount  atomic.Uint64
	memoryNotes  []string
	rootfsFile   string
	volumeFile   string
	metadataDir  string
	startedAt    time.Time
	httpTimeout  time.Duration
	egressClient func() (*http.Client, []string, error)
}

func NewAgentServer(rootfsFile, volumeFile, metadataDir string) *AgentServer {
	s := &AgentServer{
		rootfsFile:  rootfsFile,
		volumeFile:  volumeFile,
		metadataDir: metadataDir,
		startedAt:   time.Now().UTC(),
		httpTimeout: 10 * time.Second,
	}
	s.egressClient = s.buildEgressClient
	return s
}

func (s *AgentServer) readActorIdentity() ActorIdentity {
	readTrim := func(filename string) string {
		data, err := os.ReadFile(filepath.Join(s.metadataDir, filename))
		if err != nil {
			return "unknown"
		}
		return strings.TrimSpace(string(data))
	}
	return ActorIdentity{
		Name:     readTrim("actor-name"),
		Atespace: readTrim("atespace"),
		UID:      readTrim("actor-uid"),
	}
}

func readKernelVersion() string {
	data, err := os.ReadFile("/proc/version")
	if err != nil {
		return "unavailable"
	}
	return strings.TrimSpace(string(data))
}

func (s *AgentServer) readRootfsCountLocked() int {
	data, err := os.ReadFile(s.rootfsFile)
	if err != nil {
		return 0
	}
	v, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil {
		return 0
	}
	return v
}

func (s *AgentServer) writeRootfsCountLocked(val int) error {
	if err := os.MkdirAll(filepath.Dir(s.rootfsFile), 0o755); err != nil {
		return err
	}
	return os.WriteFile(s.rootfsFile, []byte(strconv.Itoa(val)), 0o644)
}

func (s *AgentServer) readDurableStateLocked() DurableState {
	data, err := os.ReadFile(s.volumeFile)
	if err != nil {
		return DurableState{Notes: []string{}}
	}
	var st DurableState
	if err := json.Unmarshal(data, &st); err != nil {
		return DurableState{Notes: []string{}}
	}
	if st.Notes == nil {
		st.Notes = []string{}
	}
	return st
}

func (s *AgentServer) writeDurableStateLocked(st DurableState) error {
	if err := os.MkdirAll(filepath.Dir(s.volumeFile), 0o755); err != nil {
		return err
	}
	payload, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(s.volumeFile, payload, 0o644)
}

func (s *AgentServer) buildEgressClient() (*http.Client, []string, error) {
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}

	var loadedFiles []string
	certDir := os.Getenv("SSL_CERT_DIR")
	if certDir != "" {
		for _, dir := range filepath.SplitList(certDir) {
			entries, readErr := os.ReadDir(dir)
			if readErr != nil {
				continue
			}
			for _, entry := range entries {
				if entry.IsDir() {
					continue
				}
				fullPath := filepath.Join(dir, entry.Name())
				pemBytes, fileErr := os.ReadFile(fullPath)
				if fileErr != nil {
					continue
				}
				if pool.AppendCertsFromPEM(pemBytes) {
					loadedFiles = append(loadedFiles, fullPath)
				}
			}
		}
	}

	certFile := os.Getenv("SSL_CERT_FILE")
	if certFile != "" {
		if pemBytes, fileErr := os.ReadFile(certFile); fileErr == nil {
			if pool.AppendCertsFromPEM(pemBytes) {
				loadedFiles = append(loadedFiles, certFile)
			}
		}
	}

	sort.Strings(loadedFiles)

	transport := &http.Transport{
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			RootCAs:    pool,
		},
	}

	return &http.Client{
		Transport: transport,
		Timeout:   s.httpTimeout,
	}, loadedFiles, nil
}

func (s *AgentServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/readyz", s.handleReadyz)
	mux.HandleFunc("/healthz", s.handleHealthz)
	mux.HandleFunc("/step", s.handleStep)
	mux.HandleFunc("/state", s.handleState)
	mux.HandleFunc("/egress/fetch", s.handleEgressFetch)
	mux.HandleFunc("/env-audit", s.handleEnvAudit)
	mux.HandleFunc("/", s.handleRoot)
	return mux
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func (s *AgentServer) handleReadyz(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ready\n"))
}

func (s *AgentServer) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	hostname, _ := os.Hostname()
	writeJSON(w, http.StatusOK, HealthResponse{
		Status:        "ok",
		Actor:         s.readActorIdentity(),
		Hostname:      hostname,
		PID:           os.Getpid(),
		GoVersion:     runtime.Version(),
		Arch:          runtime.GOARCH,
		KernelVersion: readKernelVersion(),
		StartedAt:     s.startedAt.Format(time.RFC3339),
	})
}

func (s *AgentServer) handleRoot(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	if r.Method == http.MethodPost {
		s.handleStep(w, r)
		return
	}
	s.handleState(w, r)
}

func (s *AgentServer) handleStep(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "use POST /step"})
		return
	}

	var req StepRequest
	if r.Body != nil {
		defer r.Body.Close()
		body, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if len(strings.TrimSpace(string(body))) > 0 {
			if err := json.Unmarshal(body, &req); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
				return
			}
		}
	}

	s.mu.Lock()
	rootfsCount := s.readRootfsCountLocked() + 1
	if err := s.writeRootfsCountLocked(rootfsCount); err != nil {
		s.mu.Unlock()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": fmt.Sprintf("write rootfs state: %v", err)})
		return
	}

	durable := s.readDurableStateLocked()
	durable.VolumeCount++
	if req.Note != "" {
		durable.Notes = append(durable.Notes, req.Note)
	}
	if err := s.writeDurableStateLocked(durable); err != nil {
		s.mu.Unlock()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": fmt.Sprintf("write durable state: %v", err)})
		return
	}

	memCount := s.memoryCount.Add(1)
	if req.Note != "" {
		s.memoryNotes = append(s.memoryNotes, req.Note)
	}
	memNotesCopy := append([]string{}, s.memoryNotes...)
	s.mu.Unlock()

	hostname, _ := os.Hostname()
	resp := StateResponse{
		Actor:       s.readActorIdentity(),
		MemoryCount: memCount,
		RootfsCount: rootfsCount,
		VolumeCount: durable.VolumeCount,
		MemoryNotes: memNotesCopy,
		VolumeNotes: durable.Notes,
		Hostname:    hostname,
		PID:         os.Getpid(),
		StartedAt:   s.startedAt.Format(time.RFC3339),
	}

	slog.Info("Handled agent step",
		slog.String("actor", resp.Actor.Atespace+"/"+resp.Actor.Name),
		slog.Uint64("memory_count", resp.MemoryCount),
		slog.Int("rootfs_count", resp.RootfsCount),
		slog.Int("volume_count", resp.VolumeCount),
	)
	writeJSON(w, http.StatusOK, resp)
}

func (s *AgentServer) handleState(w http.ResponseWriter, _ *http.Request) {
	s.mu.Lock()
	memCount := s.memoryCount.Load()
	memNotesCopy := append([]string{}, s.memoryNotes...)
	rootfsCount := s.readRootfsCountLocked()
	durable := s.readDurableStateLocked()
	s.mu.Unlock()

	hostname, _ := os.Hostname()
	writeJSON(w, http.StatusOK, StateResponse{
		Actor:       s.readActorIdentity(),
		MemoryCount: memCount,
		RootfsCount: rootfsCount,
		VolumeCount: durable.VolumeCount,
		MemoryNotes: memNotesCopy,
		VolumeNotes: durable.Notes,
		Hostname:    hostname,
		PID:         os.Getpid(),
		StartedAt:   s.startedAt.Format(time.RFC3339),
	})
}

func (s *AgentServer) handleEgressFetch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "use POST /egress/fetch"})
		return
	}

	defer r.Body.Close()
	var req EgressFetchRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}
	if strings.TrimSpace(req.URL) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "url field is required"})
		return
	}
	method := req.Method
	if method == "" {
		method = http.MethodGet
	}

	start := time.Now()
	client, loadedFiles, err := s.egressClient()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, EgressFetchResponse{
			URL:            req.URL,
			Error:          err.Error(),
			TrustBundleDir: os.Getenv("SSL_CERT_DIR"),
			DurationMs:     time.Since(start).Milliseconds(),
		})
		return
	}
	defer client.CloseIdleConnections()

	outReq, err := http.NewRequestWithContext(r.Context(), method, req.URL, nil)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, EgressFetchResponse{
			URL:            req.URL,
			Error:          err.Error(),
			TrustBundleDir: os.Getenv("SSL_CERT_DIR"),
			LoadedCAFiles:  loadedFiles,
			DurationMs:     time.Since(start).Milliseconds(),
		})
		return
	}
	for k, v := range req.Headers {
		outReq.Header.Set(k, v)
	}

	resp, err := client.Do(outReq)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, EgressFetchResponse{
			URL:            req.URL,
			Error:          err.Error(),
			TrustBundleDir: os.Getenv("SSL_CERT_DIR"),
			LoadedCAFiles:  loadedFiles,
			DurationMs:     time.Since(start).Milliseconds(),
		})
		return
	}
	defer resp.Body.Close()

	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	writeJSON(w, http.StatusOK, EgressFetchResponse{
		URL:            req.URL,
		StatusCode:     resp.StatusCode,
		Headers:        resp.Header,
		Body:           string(bodyBytes),
		TrustBundleDir: os.Getenv("SSL_CERT_DIR"),
		LoadedCAFiles:  loadedFiles,
		DurationMs:     time.Since(start).Milliseconds(),
	})
}

func (s *AgentServer) handleEnvAudit(w http.ResponseWriter, _ *http.Request) {
	safeKeys := map[string]bool{
		"PATH":          true,
		"HOME":          true,
		"HOSTNAME":      true,
		"SSL_CERT_DIR":  true,
		"SSL_CERT_FILE": true,
		"AGENT_ROLE":    true,
	}
	secretKeywords := []string{"KEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "BEARER"}

	safeEnv := make(map[string]string)
	var suspicious []string
	allEnv := os.Environ()

	for _, entry := range allEnv {
		k, v, ok := strings.Cut(entry, "=")
		if !ok {
			continue
		}
		if safeKeys[k] {
			safeEnv[k] = v
		}
		upper := strings.ToUpper(k)
		for _, kw := range secretKeywords {
			if strings.Contains(upper, kw) {
				suspicious = append(suspicious, k)
				break
			}
		}
	}
	sort.Strings(suspicious)

	writeJSON(w, http.StatusOK, EnvAuditResponse{
		Actor:                 s.readActorIdentity(),
		SafeEnvVars:           safeEnv,
		SuspiciousSecretNames: suspicious,
		TotalEnvCount:         len(allEnv),
		ZeroSecretsVerified:   len(suspicious) == 0,
	})
}

func main() {
	port := flag.Int("port", 80, "Primary HTTP listen port")
	extraPort := flag.Int("extra-port", 0, "Optional secondary HTTP port for CONNECT tunnel demos")
	rootfsFile := flag.String("rootfs-file", "/var/tmp/agent-rootfs-counter.txt", "Counter file path on container root filesystem")
	volumeFile := flag.String("volume-file", "/data/workspace/agent-state.json", "State file path on durableDir volume")
	metadataDir := flag.String("metadata-dir", "/run/ate", "Directory containing projected systemInfo actorMetadata files")
	sigtermSleep := flag.Duration("sigterm-sleep", 2*time.Second, "Graceful wait period on SIGTERM")
	flag.Parse()

	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))

	agent := NewAgentServer(*rootfsFile, *volumeFile, *metadataDir)
	handler := agent.Handler()

	primarySrv := &http.Server{
		Addr:              fmt.Sprintf(":%d", *port),
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
	}

	var extraSrv *http.Server
	if *extraPort > 0 {
		extraSrv = &http.Server{
			Addr:              fmt.Sprintf(":%d", *extraPort),
			Handler:           handler,
			ReadHeaderTimeout: 10 * time.Second,
		}
		go func() {
			slog.Info("Starting extra HTTP listener", slog.Int("port", *extraPort))
			if err := extraSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				slog.Error("Extra listener failed", slog.Any("error", err))
			}
		}()
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		sig := <-sigCh
		slog.Info("Received termination signal", slog.String("signal", sig.String()), slog.Duration("grace", *sigtermSleep))
		ctx, cancel := context.WithTimeout(context.Background(), *sigtermSleep)
		defer cancel()
		_ = primarySrv.Shutdown(ctx)
		if extraSrv != nil {
			_ = extraSrv.Shutdown(ctx)
		}
	}()

	slog.Info("Starting stateful-agent", slog.Int("port", *port), slog.String("rootfs_file", *rootfsFile), slog.String("volume_file", *volumeFile))
	if err := primarySrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		slog.Error("Server failed", slog.Any("error", err))
		os.Exit(1)
	}
}
