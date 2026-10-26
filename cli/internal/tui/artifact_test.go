package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/webui"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/ansi"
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
	plain := ansi.Strip(rendered)
	if !strings.Contains(plain, "↗ open artifact albedo updated: release timeline · v2 · ⧉") || !strings.Contains(rendered, "albedo:artifact:artifact-1.2") {
		t.Fatalf("unexpected row: %q", rendered)
	}
}

func TestArtifactRowClickOpensOrCopiesLink(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	web := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) }))
	defer web.Close()
	data, _ := json.Marshal(webui.Manifest{PID: os.Getpid(), URL: web.URL})
	if err := os.WriteFile(filepath.Join(home, "web.json"), data, 0o600); err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/extensions/artifacts/items/artifact-1" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"id":"artifact-1","key":"0123456789abcdef0123456789abcdef","title":"release timeline","version":2,"versions":2,"entry":"index.html","session_id":"s","session_name":null,"session_deleted":false,"workspace":"/w","created_at":1,"updated_at":2,"bytes":10,"history":[]}`))
	}))
	defer api.Close()

	m := newTestChatModel(t, &daemon.Session{ID: "s"})
	m.SetSize(100, 30)
	m.artifactConn = daemon.NewConnection(daemon.ConnectionSnapshot{Port: api.Listener.Addr().(*net.TCPAddr).Port, Token: "t", Version: daemon.ProtocolVersion}, nil)
	var opened string
	m.openBrowser = func(url string) { opened = url }
	act := daemon.ToolActivity{Kind: "artifact", Target: "release timeline", Artifact: &daemon.ArtifactActivity{ID: "artifact-1", Version: 1}}
	m.appendSettledEntry(traced([]daemon.ToolActivity{act}))
	m.refreshViewportContent()

	row := rowWith(t, m.frameLines, "↗ open artifact")
	plain := strings.TrimRight(ansi.Strip(m.frameLines[row]), " ")
	wantURL := web.URL + "/frame/artifact-1.0123456789abcdef0123456789abcdef/latest/"

	cmd := m.actAtCol(row, 4)
	if cmd == nil {
		t.Fatal("expected open command")
	}
	msg := cmd()
	m, _ = m.Update(msg)
	if opened != wantURL {
		t.Fatalf("opened %q (err=%v), want %q", opened, msg.(artifactOpenResult).Err, wantURL)
	}

	opened = ""
	copyCol := ansi.StringWidth(plain) - 1
	cmd = m.actAtCol(row, copyCol)
	if cmd == nil {
		t.Fatal("expected copy command")
	}
	res := cmd()
	got, ok := res.(artifactOpenResult)
	if !ok || got.Copied != wantURL {
		t.Fatalf("copy result = %#v, want Copied %q", res, wantURL)
	}
	m, copyCmd := m.Update(res)
	if copyCmd == nil || m.CopyStatus != "copied" || opened != "" {
		t.Fatalf("copy update: status=%q opened=%q cmd=%v", m.CopyStatus, opened, copyCmd)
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
