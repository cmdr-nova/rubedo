package tui

import (
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// creationReceiptFake admits session creations, drops the first
// acknowledgement, and answers receipt lookups as unavailable until released.
type creationReceiptFake struct {
	mu        sync.Mutex
	created   map[string]json.RawMessage
	dropped   bool
	available atomic.Bool
}

func (fake *creationReceiptFake) serve(w http.ResponseWriter, r *http.Request) {
	id, found := strings.CutPrefix(r.URL.Path, "/sessions/")
	if !found || strings.Contains(id, "/") {
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		return
	}
	body, _ := io.ReadAll(r.Body)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	stored, exists := fake.created[id]
	switch r.Method {
	case http.MethodPut:
		if exists {
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "the session exists")
			return
		}
		var submitted map[string]any
		_ = json.Unmarshal(body, &submitted)
		for _, key := range []string{"name", "provider_profile", "model", "effort"} {
			if _, present := submitted[key]; !present {
				submitted[key] = nil
			}
		}
		var err error
		stored, err = json.Marshal(submitted)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		fake.created[id] = stored
		if !fake.dropped {
			fake.dropped = true
			if socket, _, err := w.(http.Hijacker).Hijack(); err == nil {
				_ = socket.Close()
			}
			return
		}
		w.WriteHeader(http.StatusCreated)
	case http.MethodGet:
		if !fake.available.Load() {
			testwire.WriteProblem(w, http.StatusServiceUnavailable, "receipt_unavailable", "receipt unavailable")
			return
		}
		if !exists {
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such session")
			return
		}
	default:
		testwire.WriteProblem(w, http.StatusMethodNotAllowed, "method_not_allowed", "unsupported")
		return
	}
	var submitted map[string]any
	_ = json.Unmarshal(stored, &submitted)
	session := testwire.Session(id, testwire.GenerationA, 0)
	session["workspace"] = submitted["workspace"]
	session["creation"] = map[string]any{"submitted": stored, "resolved": map[string]any{"workspace": submitted["workspace"], "provider_profile": nil, "model": nil, "effort": nil}}
	w.Header().Set("ETag", `"revision-a"`)
	if err := json.NewEncoder(w).Encode(session); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

// A creation whose outcome is uncertain is recovered after the user has
// opened another session: the created session joins the list once, and the
// user's choice stays open.
func TestUncertainCreationRecoveryKeepsTheSelectedSession(t *testing.T) {
	fake := &creationReceiptFake{created: map[string]json.RawMessage{}}
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		fake.serve(w, r)
	}))
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	initial := &daemon.Session{ID: "initial", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{}, initial, initial.Workspace, false, nil)
	t.Cleanup(app.Chat.Close)
	app.Tick = func(_ time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
		return func() tea.Msg { return fn(time.Now()) }
	}

	handle, err := daemon.NewCreation(daemon.CreateSessionRequest{Workspace: "/work/new"})
	if err != nil {
		t.Fatal(err)
	}
	admit := app.Client.Dispatch(sessionCreationPreparedMsg{Conn: conn, Handle: handle, Gen: app.SessionGen})
	if admit == nil {
		t.Fatal("prepared creation was not admitted")
	}
	uncertain, ok := admit().(sessionCreatedMsg)
	if _, isUncertain := errors.AsType[*daemon.UncertainOutcomeError](uncertain.Err); !ok || !isUncertain {
		t.Fatalf("fixture did not leave the creation uncertain: %#v", uncertain)
	}

	other := daemon.Session{ID: "other", Workspace: "/work/other"}
	app.Client.Dispatch(FolderOpenSessionMsg{Session: other})
	recovery := app.Client.Dispatch(uncertain)
	if recovery == nil {
		t.Fatal("navigation discarded the uncertain creation")
	}
	fake.available.Store(true)
	resolve := app.Client.Dispatch(recovery())
	if resolve == nil {
		t.Fatal("recovery did not read the creation receipt")
	}
	app.Client.Dispatch(resolve())

	if app.ActiveSession == nil || app.ActiveSession.ID != other.ID {
		t.Fatal("recovering an older creation replaced the selected session")
	}
	listed := 0
	for _, session := range app.Sessions {
		if session.ID == handle.ID() {
			listed++
		}
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if listed != 1 || len(fake.created) != 1 {
		t.Fatalf("recovered session listed %d times, daemon holds %d", listed, len(fake.created))
	}
}
