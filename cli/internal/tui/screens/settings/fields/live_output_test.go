package fields

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strconv"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/tui/screens/settings"

	tea "charm.land/bubbletea/v2"
)

// The live output row steps through the modes and saves each under the ui
// validator the last save returned; ctrl+x on the field restores capped.
func TestLiveOutputPicksSaveTheSharedMode(t *testing.T) {
	var bodies []string
	revision := 1
	etag := func() string { return `"ui-` + strconv.Itoa(revision) + `"` }
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if r.Method != http.MethodPatch || r.URL.Path != "/settings/ui" || r.Header.Get("If-Match") != etag() {
			t.Errorf("unexpected %s %s If-Match %s", r.Method, r.URL.Path, r.Header.Get("If-Match"))
		}
		bodies = append(bodies, string(body))
		var patch map[string]any
		_ = json.Unmarshal(body, &patch)
		revision++
		ui := map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}, "live_output": patch["live_output"]}
		_ = json.NewEncoder(w).Encode(map[string]any{"group": "ui", "resource": map[string]any{"url": "/settings/ui", "etag": etag(), "value": ui}, "application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}}})
	})
	m := ForDestination(conn, settings.ChatDisplay, nil, nil)
	m.SetSize(100, 24)
	m, _ = m.Update(LoadedMsg{Gen: m.Generation, UI: daemon.UIPreferences{LiveOutput: "capped", ETag: etag()}})
	press := func(keys ...tea.KeyPressMsg) {
		for _, key := range keys {
			var cmd tea.Cmd
			m, cmd = m.Update(key)
			if cmd != nil {
				m, _ = m.Update(cmd())
			}
		}
	}
	down, up := tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeyUp}
	right, reset := tea.KeyPressMsg{Code: tea.KeyRight}, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl}
	press(down, down, right)
	if m.UI.LiveOutput != "off" || m.Error != "" {
		t.Fatalf("after right the screen holds %q, error %q", m.UI.LiveOutput, m.Error)
	}
	press(right)
	press(up, reset)
	want := []string{`{"live_output":"off"}`, `{"live_output":"stream"}`, `{"live_output":"capped"}`}
	if !slices.Equal(bodies, want) || m.UI.LiveOutput != "capped" {
		t.Fatalf("patches %q, want %q; screen holds %q", bodies, want, m.UI.LiveOutput)
	}
}
