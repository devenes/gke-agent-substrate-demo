package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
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
	"sort"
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

type ToolRequest struct {
	Tool    string `json:"tool"`
	Input   string `json:"input"`
	Name    string `json:"name,omitempty"`
	Content string `json:"content,omitempty"`
}

type ToolResponse struct {
	Tool            string        `json:"tool"`
	Result          any           `json:"result"`
	InvocationCount uint64        `json:"invocation_count"`
	Actor           ActorIdentity `json:"actor"`
	Hostname        string        `json:"hostname"`
}

type ToolServer struct {
	mu          sync.Mutex
	invocations atomic.Uint64
	workspace   string
	metadataDir string
}

func NewToolServer(workspace, metadataDir string) *ToolServer {
	return &ToolServer{
		workspace:   workspace,
		metadataDir: metadataDir,
	}
}

func (s *ToolServer) readActorIdentity() ActorIdentity {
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

func (s *ToolServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ready\n"))
	})
	mux.HandleFunc("/info", s.handleInfo)
	mux.HandleFunc("/run", s.handleRun)
	mux.HandleFunc("/workspace", s.handleWorkspace)
	return mux
}

func writeToolJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *ToolServer) handleInfo(w http.ResponseWriter, _ *http.Request) {
	hostname, _ := os.Hostname()
	writeToolJSON(w, http.StatusOK, map[string]any{
		"service":          "tool-runner",
		"actor":            s.readActorIdentity(),
		"hostname":         hostname,
		"invocation_count": s.invocations.Load(),
		"supported_tools":  []string{"word_count", "sha256", "save_artifact"},
	})
}

func (s *ToolServer) handleRun(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeToolJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "use POST /run"})
		return
	}
	defer r.Body.Close()

	var req ToolRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		writeToolJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}

	var result any
	switch req.Tool {
	case "word_count":
		words := strings.Fields(req.Input)
		result = map[string]int{
			"words": len(words),
			"chars": len(req.Input),
		}
	case "sha256":
		sum := sha256.Sum256([]byte(req.Input))
		result = map[string]string{
			"sha256": hex.EncodeToString(sum[:]),
		}
	case "save_artifact":
		cleanName := filepath.Base(strings.TrimSpace(req.Name))
		if cleanName == "" || cleanName == "." || cleanName == "/" {
			writeToolJSON(w, http.StatusBadRequest, map[string]string{"error": "name is required for save_artifact"})
			return
		}
		s.mu.Lock()
		err := os.MkdirAll(s.workspace, 0o755)
		if err == nil {
			err = os.WriteFile(filepath.Join(s.workspace, cleanName), []byte(req.Content), 0o644)
		}
		s.mu.Unlock()
		if err != nil {
			writeToolJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		result = map[string]any{
			"saved": cleanName,
			"bytes": len(req.Content),
		}
	default:
		writeToolJSON(w, http.StatusBadRequest, map[string]string{"error": fmt.Sprintf("unsupported tool %q", req.Tool)})
		return
	}

	count := s.invocations.Add(1)
	hostname, _ := os.Hostname()
	writeToolJSON(w, http.StatusOK, ToolResponse{
		Tool:            req.Tool,
		Result:          result,
		InvocationCount: count,
		Actor:           s.readActorIdentity(),
		Hostname:        hostname,
	})
}

func (s *ToolServer) handleWorkspace(w http.ResponseWriter, _ *http.Request) {
	s.mu.Lock()
	entries, err := os.ReadDir(s.workspace)
	s.mu.Unlock()
	if err != nil && !os.IsNotExist(err) {
		writeToolJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	files := make([]string, 0, len(entries))
	for _, entry := range entries {
		if !entry.IsDir() {
			files = append(files, entry.Name())
		}
	}
	sort.Strings(files)
	writeToolJSON(w, http.StatusOK, map[string]any{
		"actor": s.readActorIdentity(),
		"files": files,
	})
}

func main() {
	port := flag.Int("port", 80, "HTTP listen port")
	workspace := flag.String("workspace", "/data/tools", "Durable workspace directory for tool artifacts")
	metadataDir := flag.String("metadata-dir", "/run/ate", "Directory containing projected systemInfo actorMetadata files")
	flag.Parse()

	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))

	srv := &http.Server{
		Addr:              fmt.Sprintf(":%d", *port),
		Handler:           NewToolServer(*workspace, *metadataDir).Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-sigCh
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()

	slog.Info("Starting tool-runner", slog.Int("port", *port), slog.String("workspace", *workspace))
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		slog.Error("Server failed", slog.Any("error", err))
		os.Exit(1)
	}
}
