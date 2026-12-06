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

	// Verify sha256 tool and /info metadata.
	shaBody, _ := json.Marshal(ToolRequest{Tool: "sha256", Input: "substrate"})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/run", bytes.NewReader(shaBody)))
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte("sha256")) {
		t.Fatalf("sha256 failed: %d %s", rec.Code, rec.Body.String())
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/info", nil))
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte(`"invocation_count":3`)) {
		t.Fatalf("unexpected /info response: %d %s", rec.Code, rec.Body.String())
	}

	// Verify path traversal attempts are clamped to workspace base filename.
	travBody, _ := json.Marshal(ToolRequest{Tool: "save_artifact", Name: "../../escape.txt", Content: "safe"})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/run", bytes.NewReader(travBody)))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected sanitized save_artifact 200, got %d", rec.Code)
	}
	if _, err := os.Stat(filepath.Join(workspace, "escape.txt")); err != nil {
		t.Fatalf("expected escape.txt inside workspace: %v", err)
	}
	if _, err := os.Stat(filepath.Join(tmp, "escape.txt")); !os.IsNotExist(err) {
		t.Fatalf("file escaped workspace directory")
	}

	// Verify unsupported tool and wrong method return expected 4xx codes.
	badTool, _ := json.Marshal(ToolRequest{Tool: "unknown"})
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/run", bytes.NewReader(badTool)))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for unsupported tool, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/run", nil))
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 on GET /run, got %d", rec.Code)
	}
}
