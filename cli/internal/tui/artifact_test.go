package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestFindOrStartWebUsesLiveManifest(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) }))
	defer server.Close()
	data, _ := json.Marshal(webui.Manifest{PID: os.Getpid(), URL: server.URL})
	if err := os.WriteFile(filepath.Join(home, "web.json"), data, 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := findOrStartWeb(t.Context())
	if err != nil || got != server.URL {
		t.Fatalf("manifest discovery = %q, %v", got, err)
	}
}

func TestArtifactRowHasVersionedOpenAction(t *testing.T) {
	version := int64(2)
	trace := &daemon.ToolTrace{Activities: []daemon.ToolActivity{{Kind: "artifact", Target: "release timeline", Artifact: &daemon.ArtifactActivity{ID: "artifact-1", Version: version}}}}
	rendered := (TranscriptRenderer{}).RenderToolTrace(trace, DisplayFlags{}, 120)
	if !strings.Contains(rendered, "↗ open artifact albedo updated: release timeline · v2") || !strings.Contains(rendered, "albedo:artifact:artifact-1.2") {
		t.Fatalf("unexpected row: %q", rendered)
	}
}

func TestClosedBurstKeepsTheNewestArtifactRow(t *testing.T) {
	made := func(version int64) HistoryEntry {
		return HistoryEntry{Kind: EntryTool, ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{
			{Kind: "artifact", Target: "counter", Artifact: &daemon.ArtifactActivity{ID: "abc", Version: version}},
		}}}
	}
	rendered := (TranscriptRenderer{}).RenderBurst([]HistoryEntry{made(1), made(2)}, DisplayFlags{}, 120)
	if strings.Count(rendered, "albedo:artifact:") != 1 || !strings.Contains(rendered, "albedo:artifact:abc.2") {
		t.Fatalf("a closed burst should offer the newest version once: %q", rendered)
	}
}

// fakeWeb stands in for the albedo binary: the script is what `albedo web
// --no-open` does, and a live manifest is what a started server leaves behind.
func fakeWeb(t *testing.T, script string) (executable, manifest string) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) }))
	t.Cleanup(server.Close)
	data, _ := json.Marshal(webui.Manifest{PID: os.Getpid(), URL: server.URL})
	t.Setenv("FAKE_WEB_MANIFEST", string(data))
	executable = filepath.Join(t.TempDir(), "albedo")
	if err := os.WriteFile(executable, []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
	return executable, filepath.Join(home, "web.json")
}

func TestStartWebFallsBackToAFreePortWhenTheDefaultIsTaken(t *testing.T) {
	executable, manifest := fakeWeb(t, `case "$*" in
*"--port 0"*) printf '%s' "$FAKE_WEB_MANIFEST" > "$ALBEDO_HOME/web.json" ;;
*) echo "cannot listen on 0.0.0.0:4317: address already in use" >&2; exit 1 ;;
esac`)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	got, err := startWeb(ctx, executable, manifest)
	if err != nil || !strings.HasPrefix(got, "http://127.0.0.1:") {
		t.Fatalf("startWeb = %q, %v; want the server the --port 0 attempt started", got, err)
	}
}

func TestStartWebReportsWhyTheServerDidNotStart(t *testing.T) {
	executable, manifest := fakeWeb(t, `echo "cannot listen on 0.0.0.0:4317: address already in use" >&2; exit 1`)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	started := time.Now()
	_, err := startWeb(ctx, executable, manifest)
	if err == nil || !strings.Contains(err.Error(), "address already in use") {
		t.Fatalf("startWeb error = %v; want the child's own message", err)
	}
	if time.Since(started) > time.Second {
		t.Fatalf("a dead child was waited on for %s", time.Since(started))
	}
}
