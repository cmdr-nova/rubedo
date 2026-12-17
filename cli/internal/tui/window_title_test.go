package tui

// These unit tests read Bubble Tea's title metadata, which the daemon E2E
// tests cannot see: terminal capture holds only the rendered body.
import (
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/tui/chrome"

	"pgregory.net/rapid"
)

func TestWindowTitleTracksActiveSession(t *testing.T) {
	t.Setenv("ALBEDO_WINDOW_TITLE", "id")
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	first := daemon.Session{ID: "01901234-1234-5678-9012-123456789012", Title: "First"}
	second := daemon.Session{ID: "01901234-1234-5678-9012-123456789013", Title: "Second"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{first, second}}, &first, "", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	assertTitle := func(name, id string) {
		t.Helper()
		if got, want := app.Client.View().WindowTitle, name+" — albedo ["+id+"]"; got != want {
			t.Fatalf("title = %q, want %q", got, want)
		}
	}
	assertTitle("First", first.ID)
	first.Title = "Renamed"
	app.Client.Update(chrome.SessionRenamedMsg{Configuration: daemon.SessionConfiguration{Value: protocol.SessionConfiguration{ID: first.ID, Name: &first.Title}}})
	assertTitle("Renamed", first.ID)
	// Renaming another session must not retitle this window.
	second.Title = "Other renamed"
	app.Client.Update(chrome.SessionRenamedMsg{Configuration: daemon.SessionConfiguration{Value: protocol.SessionConfiguration{ID: second.ID, Name: &second.Title}}})
	assertTitle("Renamed", first.ID)
	app.State = AppStateSessionPicker
	app.Client.Update(PickerSelectMsg{ID: second.ID})
	assertTitle("Other renamed", second.ID)
	snapshot := second
	snapshot.Title = "Snapshot name"
	app.Client.Update(ChatStreamEventMsg{
		SessionID: second.ID, Generation: app.Chat.Generation,
		Event: daemon.StreamEvent{Type: daemon.EventReset, Snapshot: &snapshot},
	})
	assertTitle("Snapshot name", second.ID)
	// A reset from an old stream must not rename the newly selected session.
	app.Client.Update(ChatStreamEventMsg{
		SessionID: first.ID, Generation: app.Chat.Generation,
		Event: daemon.StreamEvent{Type: daemon.EventReset, Snapshot: &first},
	})
	assertTitle("Snapshot name", second.ID)
	snapshot.Title = "Listing name"
	app.Client.Update(sessionsLoadedMsg{Gen: app.SessionGen, Sessions: []daemon.Session{snapshot}})
	assertTitle("Listing name", second.ID)
}

// TestWindowTitleSanitizesUntrustedNames generates session names from printable
// text mixed with C0 and C1 controls, escape sequences, bidi overrides, line
// separators, and wide runes. The title goes into an OSC payload, so it must
// never carry a control or format rune, and the session ID at its end is never
// cut while the name is capped.
func TestWindowTitleSanitizesUntrustedNames(t *testing.T) {
	pieces := []string{"a", "Rose", " ", "café", "界", "🌹", "\x00", "\x07", "\t", "\n", "\r", "\x1b", "\x1b[31m", "\x1b]2;injected\x07", "\x1b\\", "\u009b", "\u009c", "\u0085", "\u202e", "\u2066", "\u200b", "\u2028", "\ufeff", "\x7f"}
	property.Check(t, func(t *rapid.T) {
		var name strings.Builder
		for _, piece := range rapid.SliceOfN(rapid.SampledFrom(pieces), 0, 160).Draw(t, "name") {
			name.WriteString(piece)
		}
		got := windowTitle(titleWithID, &daemon.Session{ID: "full-session-id", Title: name.String()})
		shown, ok := strings.CutSuffix(got, "albedo [full-session-id]")
		if !ok {
			t.Fatalf("title %q lost its suffix", got)
		}
		if shown != "" {
			shown, ok = strings.CutSuffix(shown, " — ")
			if !ok || shown == "" {
				t.Fatalf("title %q has no name before the suffix", got)
			}
		}
		if count := utf8.RuneCountInString(shown); count > windowTitleNameLimit {
			t.Fatalf("name of %d runes in %q", count, got)
		}
		for _, r := range got {
			if r < 0x20 || (r >= 0x7f && r <= 0x9f) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' {
				t.Fatalf("title %q carries %U", got, r)
			}
		}
	})
}

// A name of wide runes is cut by runes, not bytes or cells.
func TestWindowTitleCutsANameByRunes(t *testing.T) {
	got := windowTitle(titleWithID, &daemon.Session{ID: "full-session-id", Title: "\x1b[31m" + strings.Repeat("界", 200)})
	if want := strings.Repeat("界", 120) + " — albedo [full-session-id]"; got != want {
		t.Fatalf("title = %q, want %q", got, want)
	}
}
