package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
)

// A rewind keeps the open session and gives the removed message back to the
// composer, unless the person was already writing something there.
func TestRewindReloadKeepsTheSessionAndReturnsTheMessage(t *testing.T) {
	for _, draft := range []string{"", "a draft in progress"} {
		session := daemon.Session{ID: "s", Workspace: "/work"}
		app := intentOutcomeWorkspace(t, session)
		app.Chat.TextArea.SetValue(draft)
		app.handleTreeRewindReloadMsg(TreeRewindReloadMsg{Session: session, Outcome: daemon.RewindOutcome{ArchiveSessionID: "archive-id", Input: "rewind second turn", HasInput: true}})
		if app.ActiveSession == nil || app.ActiveSession.ID != "s" || app.State != AppStateChat {
			t.Fatalf("the rewind left the session: %+v", app.ActiveSession)
		}
		want := draft
		if want == "" {
			want = "rewind second turn"
		}
		if got := app.Chat.TextArea.Value(); got != want {
			t.Fatalf("draft %q: composer holds %q, want %q", draft, got, want)
		}
	}
}
