// Another client can change a session while its extension picker is open.
// The daemon then refuses the picker's change as stale; the picker must reload
// the choices for review rather than replay the change on the new state.
package extensions

import (
	"net/http"
	"sync/atomic"
	"testing"

	"albedo/cli/internal/testutil"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/testutil/testwire"
)

func TestExtensionPickerReviewsAStaleSessionChangeWithoutReplayingIt(t *testing.T) {
	var edits atomic.Int32
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/sessions/s/catalog" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"discovery":null,"discovery_failure":{"code":"discovery_unavailable","detail":"unavailable"},"loaded":{"revision":null,"next":null,"commands":[]}}`))
			return
		}
		if r.Method != http.MethodPatch || r.URL.Path != "/sessions/s/configuration" || r.Header.Get("If-Match") != `"seen"` {
			t.Errorf("unexpected request %s %s %v", r.Method, r.URL, r.Header)
		}
		edits.Add(1)
		testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "The session changed since it was read.")
	})
	m := NewPicker(conn, "s")
	m.SetSize(100, 30)
	m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation, Extensions: []ExtensionItem{{Name: "rolling", Shelf: "memory", SessionETag: `"seen"`, GlobalETag: `"global"`}}})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter, Mod: tea.ModShift})
	if !m.Confirming() {
		t.Fatal("shift+enter did not ask to change this session")
	}
	m, change := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if change == nil {
		t.Fatal("confirming sent no change")
	}
	refused, ok := change().(extensionToggledMsg)
	if !ok || refused.Err == nil {
		t.Fatalf("the stale change was not refused: %#v", refused)
	}
	m, next := m.Update(refused)
	if m.Saving || !m.Loading || m.Confirming() || m.Error != "" || next == nil {
		t.Fatalf("a stale change did not return to review: saving=%v loading=%v confirming=%v error=%q", m.Saving, m.Loading, m.Confirming(), m.Error)
	}
	// The follow-up reads the choices again (discovery is unavailable here);
	// it must not be the change sent a second time.
	if _, replayed := next().(extensionToggledMsg); replayed || edits.Load() != 1 {
		t.Fatalf("the picker replayed the stale change: %d edits", edits.Load())
	}
}
