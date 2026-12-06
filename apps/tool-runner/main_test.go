package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestToolRunnerEndpoints(t *testing.T) {
	tmp := t.TempDir()
	workspace := filepath.Join(tmp, "tools")
	meta := filepath.Join(tmp, "meta")
	if err := os.MkdirAll(meta, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(meta, "actor-name"), []byte("tool-01"), 0o644)
	_ = os.WriteFile(filepath.Join(meta, "atespace"), []byte("tenant-beta"), 0o644)
	_ = os.WriteFile(filepath.Join(meta, "actor-uid"), []byte("uid-tool"), 0o644)

	h := NewToolServer(workspace, meta).Handler()

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /readyz, got %d", rec.Code)
	}

	reqBody, _ := json.Marshal(ToolRequest{Tool: "word_count", Input: "agent substrate on gke"})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/run", bytes.NewReader(reqBody)))
	if rec.Code != http.StatusOK {
		t.Fatalf("word_count failed: %d %s", rec.Code, rec.Body.String())
	}
	var resp ToolResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.InvocationCount != 1 || resp.Actor.Atespace != "tenant-beta" {
		t.Fatalf("unexpected response: %+v", resp)
	}

	saveBody, _ := json.Marshal(ToolRequest{Tool: "save_artifact", Name: "report.txt", Content: "ok"})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/run", bytes.NewReader(saveBody)))
	if rec.Code != http.StatusOK {
		t.Fatalf("save_artifact failed: %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/workspace", nil))
	if !bytes.Contains(rec.Body.Bytes(), []byte("report.txt")) {
		t.Fatalf("expected report.txt in workspace listing: %s", rec.Body.String())
	}
}
