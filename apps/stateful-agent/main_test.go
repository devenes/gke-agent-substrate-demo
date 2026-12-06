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

func setupTestServer(t *testing.T) (*AgentServer, string, string, string) {
	t.Helper()
	tmp := t.TempDir()
	rootfsFile := filepath.Join(tmp, "rootfs", "counter.txt")
	volumeFile := filepath.Join(tmp, "volume", "state.json")
	metaDir := filepath.Join(tmp, "meta")
	if err := os.MkdirAll(metaDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(metaDir, "actor-name"), []byte("agent-01"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(metaDir, "atespace"), []byte("tenant-alpha"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(metaDir, "actor-uid"), []byte("uid-1234"), 0o644); err != nil {
		t.Fatal(err)
	}
	return NewAgentServer(rootfsFile, volumeFile, metaDir), rootfsFile, volumeFile, metaDir
}

func TestReadyzAndHealthz(t *testing.T) {
	srv, _, _, _ := setupTestServer(t)
	h := srv.Handler()

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /readyz, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /healthz, got %d", rec.Code)
	}
	var health HealthResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &health); err != nil {
		t.Fatalf("decode /healthz: %v", err)
	}
	if health.Actor.Name != "agent-01" || health.Actor.Atespace != "tenant-alpha" || health.Actor.UID != "uid-1234" {
		t.Fatalf("unexpected actor identity: %+v", health.Actor)
	}
}

func TestThreeLayerStatePersistence(t *testing.T) {
	srv, rootfsFile, volumeFile, metaDir := setupTestServer(t)
	h := srv.Handler()

	for i, note := range []string{"step one", "step two"} {
		body, _ := json.Marshal(StepRequest{Note: note})
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/step", bytes.NewReader(body)))
		if rec.Code != http.StatusOK {
			t.Fatalf("step %d failed with status %d", i+1, rec.Code)
		}
		var state StateResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &state); err != nil {
			t.Fatal(err)
		}
		want := i + 1
		if int(state.MemoryCount) != want || state.RootfsCount != want || state.VolumeCount != want {
			t.Fatalf("step %d counts mismatch: mem=%d rootfs=%d vol=%d", want, state.MemoryCount, state.RootfsCount, state.VolumeCount)
		}
	}

	// Simulate ROOTFS fidelity restore (new process memory, preserved rootfs + durable volume).
	srvAfterRootfs := NewAgentServer(rootfsFile, volumeFile, metaDir)
	rec := httptest.NewRecorder()
	srvAfterRootfs.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/step", bytes.NewReader([]byte(`{"note":"after rootfs"}`))))
	var afterRootfs StateResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &afterRootfs); err != nil {
		t.Fatal(err)
	}
	if afterRootfs.MemoryCount != 1 || afterRootfs.RootfsCount != 3 || afterRootfs.VolumeCount != 3 {
		t.Fatalf("expected mem=1 rootfs=3 vol=3, got %+v", afterRootfs)
	}

	// Simulate VOLUMES fidelity restore (new process memory + wiped rootfs, preserved durable volume).
	if err := os.Remove(rootfsFile); err != nil {
		t.Fatal(err)
	}
	srvAfterVolumes := NewAgentServer(rootfsFile, volumeFile, metaDir)
	rec = httptest.NewRecorder()
	srvAfterVolumes.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/step", bytes.NewReader([]byte(`{"note":"after volumes"}`))))
	var afterVolumes StateResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &afterVolumes); err != nil {
		t.Fatal(err)
	}
	if afterVolumes.MemoryCount != 1 || afterVolumes.RootfsCount != 1 || afterVolumes.VolumeCount != 4 {
		t.Fatalf("expected mem=1 rootfs=1 vol=4, got %+v", afterVolumes)
	}
}

func TestEgressFetchAndHeaderForwarding(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{
			"received_auth": r.Header.Get("Authorization"),
		})
	}))
	defer upstream.Close()

	srv, _, _, _ := setupTestServer(t)
	payload, _ := json.Marshal(EgressFetchRequest{
		URL: upstream.URL,
		Headers: map[string]string{
			"Authorization": "Bearer placeholder",
		},
	})
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/egress/fetch", bytes.NewReader(payload)))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var resp EgressFetchResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected upstream 200, got %d", resp.StatusCode)
	}
	if !bytes.Contains([]byte(resp.Body), []byte("Bearer placeholder")) {
		t.Fatalf("expected echoed Authorization header, got %s", resp.Body)
	}
}

func TestEnvAudit(t *testing.T) {
	srv, _, _, _ := setupTestServer(t)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/env-audit", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	var audit EnvAuditResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &audit); err != nil {
		t.Fatal(err)
	}
	if audit.Actor.Name != "agent-01" {
		t.Fatalf("expected actor-name agent-01, got %q", audit.Actor.Name)
	}
}
