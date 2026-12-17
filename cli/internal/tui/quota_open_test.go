package tui

import (
	"net/http"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"

	tea "charm.land/bubbletea/v2"
)

// /quota reads the daemon's /usage/quota answer. A daemon with no accounts to
// poll answers no readings, which the screen must take as settled rather than
// a failure, and esc must return to the chat.
func TestQuotaOpensOnADaemonWithoutReadingsAndLeaves(t *testing.T) {
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/usage/quota" {
			_, _ = w.Write([]byte(`{"items":[]}`))
			return
		}
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
	})
	session := daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Tick = func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { return nil }
	app.State = AppStateChat
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})

	_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/quota"})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateQuota {
		t.Fatalf("/quota opened state %v", app.State)
	}
	if app.Quota.Loading || app.Quota.Error != "" || len(app.Quota.readings) != 0 {
		t.Fatalf("the read did not settle on no readings: loading %v, error %q", app.Quota.Loading, app.Quota.Error)
	}
	_, cmd = app.Client.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateChat {
		t.Fatalf("esc left state %v", app.State)
	}
}
