package tui

import (
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

// A notice raised before any session is open follows the person into the
// session they start, and the first message they send there clears it.
func TestNoticeMovesToANewSessionAndClearsOnSend(t *testing.T) {
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.AddNotice("provider selected for new sessions")
	app.setChatSession(daemon.Session{ID: "new", Workspace: "/work"}, true)
	if len(app.Chat.Notices) != 1 {
		t.Fatalf("the notice did not follow the new session: %v", app.Chat.Notices)
	}
	var cmds []tea.Cmd
	app.Chat.submitPrompt("clear the notice", &cmds)
	if len(app.Chat.Notices) != 0 {
		t.Fatalf("the notice survived the submitted turn: %v", app.Chat.Notices)
	}
}
