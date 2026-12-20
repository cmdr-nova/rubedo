package tui

import (
	"encoding/json"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
	"albedo/cli/internal/tui/chat/commandmenu"
)

// wrappedDaemon answers GET /wrapped with each of answers in turn, the last
// one again after that, and records every request.
type wrappedDaemon struct {
	mu       sync.Mutex
	answers  [][]byte
	requests []string
}

func (f *wrappedDaemon) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.RequestURI())
	switch {
	case r.URL.Path == "/server":
		_, _ = w.Write(testwire.ServerWith("stats"))
	case r.URL.Path == "/wrapped":
		answer := f.answers[0]
		if len(f.answers) > 1 {
			f.answers = f.answers[1:]
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(answer)
	case strings.HasSuffix(r.URL.Path, "/seen") && r.Method == http.MethodPut:
		w.WriteHeader(http.StatusNoContent)
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
	}
}

func (f *wrappedDaemon) asked() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.requests)
}

// computingWrapped is the fixture's year while the daemon counts it for the
// first time: nothing to show yet.
func computingWrapped() []byte {
	return []byte(`{"year":2026,"status":"computing","available":true,"seen":false,"seen_at":null,"computed_at":null,"report":null,"kaomoji":null,"failure":null}`)
}

// wrappedWorkspace is a chat on a daemon that answers /wrapped from f, with
// timers that fire at once.
func wrappedWorkspace(t *testing.T, f *wrappedDaemon) *Workspace {
	t.Helper()
	server := testwire.NewDaemon(t, http.HandlerFunc(f.serve))
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	session := daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Tick = func(_ time.Duration, fire func(time.Time) tea.Msg) tea.Cmd {
		return func() tea.Msg { return fire(time.Now()) }
	}
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	return app
}

// noticed reports whether the chat, or the workspace before a chat shows
// notices, has one saying text.
func noticed(app *Workspace, text string) bool {
	says := func(n Notice) bool { return strings.Contains(n.Message, text) }
	return slices.ContainsFunc(app.Chat.Notices, says) || slices.ContainsFunc(app.Notices, says)
}

// A ready year nobody has seen opens over the screen the client started on,
// is marked seen once its first card is up, and esc goes back to the chat.
func TestStartupOpensAnUnseenWrappedAndMarksItSeen(t *testing.T) {
	f := &wrappedDaemon{answers: [][]byte{testwire.WrappedState}}
	app := wrappedWorkspace(t, f)
	pickerActionsSettle(t, app, app.greetWrapped())
	if app.State != AppStateWrapped {
		t.Fatalf("the greeting left state %v", app.State)
	}
	if view := ansi.Strip(app.Client.View().Content); !strings.Contains(view, "albedo wrapped") {
		t.Fatalf("the first card is not on screen:\n%s", view)
	}
	if !slices.Contains(f.asked(), "PUT /wrapped/2026/seen") {
		t.Fatalf("the shown year was not marked seen: %v", f.asked())
	}
	_, cmd := app.Client.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateChat {
		t.Fatalf("esc left state %v", app.State)
	}
}

// A year the daemon is still counting at startup is asked for again quietly,
// and once ready it is a notice: the person is using the client by then.
func TestStartupWaitsForAComputingWrappedAndOnlyMentionsIt(t *testing.T) {
	f := &wrappedDaemon{answers: [][]byte{computingWrapped(), testwire.WrappedState}}
	app := wrappedWorkspace(t, f)
	pickerActionsSettle(t, app, app.greetWrapped())
	if app.State != AppStateChat {
		t.Fatalf("a wrapped that became ready later took over the screen: %v", app.State)
	}
	if got := strings.Count(strings.Join(f.asked(), "\n"), "GET /wrapped?"); got != 2 {
		t.Fatalf("asked for the wrapped %d times, want once while computing and once ready", got)
	}
	if slices.Contains(f.asked(), "PUT /wrapped/2026/seen") {
		t.Fatal("a wrapped only mentioned was marked seen")
	}
	if !noticed(app, "your 2026 wrapped is ready ✧ /wrapped") {
		t.Fatalf("no notice that the wrapped is ready: %+v %+v", app.Chat.Notices, app.Notices)
	}
}

// A seen year, or a daemon without stats, greets with nothing.
func TestStartupSaysNothingOfASeenWrappedOrADaemonWithoutStats(t *testing.T) {
	var state map[string]any
	if err := json.Unmarshal(testwire.WrappedState, &state); err != nil {
		t.Fatal(err)
	}
	state["seen"], state["seen_at"] = true, "2026-12-01T09:00:00Z"
	seen, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	f := &wrappedDaemon{answers: [][]byte{seen}}
	app := wrappedWorkspace(t, f)
	pickerActionsSettle(t, app, app.greetWrapped())
	if app.State != AppStateChat || noticed(app, "wrapped") {
		t.Fatalf("a seen wrapped greeted: state %v", app.State)
	}

	plain := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("a daemon without stats was asked %s", r.URL.Path)
	})
	session := daemon.Session{ID: "s", Workspace: "/work"}
	without := NewWorkspace(plain, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { without.Chat.Close() })
	if cmd := without.greetWrapped(); cmd != nil {
		t.Fatal("a daemon without stats was asked for a wrapped")
	}
	for _, name := range []string{"/stats", "/wrapped"} {
		if slices.ContainsFunc(without.Chat.CommandMenu.Matches(name, len(name)), func(c commandmenu.ChatCommand) bool { return c.Name == name }) {
			t.Errorf("%s is offered by a daemon without stats", name)
		}
	}
}

// /wrapped takes a year to replay, and says how when what follows is not one.
func TestWrappedCommandPlaysTheYearAsked(t *testing.T) {
	f := &wrappedDaemon{answers: [][]byte{testwire.WrappedState}}
	app := wrappedWorkspace(t, f)
	_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/wrapped", Args: "soon"})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateChat || !slices.ContainsFunc(append(app.Chat.Notices, app.Notices...), func(n Notice) bool { return n.Error && strings.Contains(n.Message, "/wrapped takes a year") }) {
		t.Fatalf("a word for a year opened state %v without saying how", app.State)
	}
	_, cmd = app.Client.Update(ChatExecuteCommandMsg{Name: "/wrapped", Args: "2025"})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateWrapped || !slices.ContainsFunc(f.asked(), func(r string) bool { return strings.HasPrefix(r, "GET /wrapped?year=2025&") }) {
		t.Fatalf("/wrapped 2025 opened state %v after %v", app.State, f.asked())
	}
}
