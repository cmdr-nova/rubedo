// The session list carries no configuration validators, so pinning,
// renaming, archiving and deleting a listed row must read the session's
// current validator before changing it, and the picker must show each change
// without being reopened. The fake daemon checks every exchange against the
// contract, so a change sent without its validator fails here.
package tui

import (
	"encoding/json"
	"maps"
	"net/http"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testwire"

	tea "charm.land/bubbletea/v2"
)

// pickerActionsDaemon keeps each session's configuration and answers reads,
// patches and deletions the way the daemon does.
type pickerActionsDaemon struct {
	mu       sync.Mutex
	configs  map[string]map[string]any
	revision map[string]int
	deleted  []string
	requests []string
}

func (f *pickerActionsDaemon) etag(id string) string {
	return `"` + id + "-" + strings.Repeat("r", f.revision[id]+1) + `"`
}

func (f *pickerActionsDaemon) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.Path)
	id, _, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/sessions/"), "/")
	config, known := f.configs[id]
	w.Header().Set("Content-Type", "application/json")
	switch {
	case !known:
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", id)
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/configuration"):
		w.Header().Set("ETag", f.etag(id))
		if err := json.NewEncoder(w).Encode(config); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Method == http.MethodGet:
		session := testwire.Session(id, testwire.GenerationA, 0)
		session["configuration_resource"] = map[string]any{"url": "/sessions/" + id + "/configuration", "etag": f.etag(id), "value": config}
		if err := json.NewEncoder(w).Encode(session); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Header.Get("If-Match") != f.etag(id):
		testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "stale validator")
	case r.Method == http.MethodPatch:
		var patch map[string]any
		_ = json.NewDecoder(r.Body).Decode(&patch)
		if name, ok := patch["name"]; ok {
			config["name"] = name
		}
		if preferences, ok := patch["preferences"].(map[string]any); ok {
			maps.Copy(config["preferences"].(map[string]any), preferences)
		}
		f.revision[id]++
		if err := json.NewEncoder(w).Encode(map[string]any{"resource": map[string]any{"url": "/sessions/" + id + "/configuration", "etag": f.etag(id), "value": config}, "application": map[string]any{"desired_revision": "desired-b", "loaded_revision": nil, "needs_reload": false}}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Method == http.MethodDelete:
		delete(f.configs, id)
		f.deleted = append(f.deleted, id)
		if err := json.NewEncoder(w).Encode(map[string]any{"state": "complete", "deleted_count": 1, "remaining_count": 0, "deleted_ids": []string{id}, "remaining": []any{}, "truncated": false}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	default:
		testwire.WriteProblem(w, http.StatusMethodNotAllowed, "method_not_allowed", r.Method)
	}
}

func (f *pickerActionsDaemon) config(id string) map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.configs[id]
}

// pickerActionsSettle runs cmd and everything it leads to, as the event loop
// would, dropping timers and anything still waiting after a second.
func pickerActionsSettle(t *testing.T, app *Workspace, cmd tea.Cmd) {
	t.Helper()
	queue := []tea.Cmd{cmd}
	for steps := 0; len(queue) > 0; steps++ {
		if steps > 256 {
			t.Fatal("the workspace never settled")
		}
		next := queue[0]
		queue = queue[1:]
		if next == nil {
			continue
		}
		if fn := runtime.FuncForPC(reflect.ValueOf(next).Pointer()); fn != nil && strings.Contains(fn.Name(), "bubbletea/v2.Tick.func") {
			continue
		}
		done := make(chan tea.Msg, 1)
		go func() { done <- next() }()
		var msg tea.Msg
		select {
		case msg = <-done:
		case <-time.After(time.Second):
			continue
		}
		switch msg := msg.(type) {
		case nil:
		case tea.BatchMsg:
			queue = append(queue, msg...)
		default:
			if reflect.TypeOf(msg).PkgPath() == "charm.land/bubbles/v2/cursor" {
				continue
			}
			_, more := app.Client.Update(msg)
			queue = append(queue, more)
		}
	}
}

func TestSessionPickerChangesListedSessionsWithoutValidators(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}
	fake := &pickerActionsDaemon{configs: map[string]map[string]any{}, revision: map[string]int{}}
	var listed []daemon.Session
	for _, id := range []string{"pinned", "renamed", "archived"} {
		config := testwire.Session(id, testwire.GenerationA, 0)["configuration_resource"].(map[string]any)["value"].(map[string]any)
		config["preferences"] = map[string]any{"pinned": false, "pin_order": nil, "archived": false}
		fake.configs[id] = config
		listed = append(listed, daemon.Session{ID: id, Title: id, Workspace: "/work"})
	}
	conn := commandTestConnection(t, fake.serve)
	app := NewWorkspace(conn, Bootstrap{Sessions: listed}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Tick = func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { return nil }
	_, cmd := app.Client.Update(tea.WindowSizeMsg{Width: 100, Height: 30})
	pickerActionsSettle(t, app, cmd)
	app.State = AppStateSessionPicker
	app.updateSessionPickerItems()

	pick := func(id string) {
		t.Helper()
		app.SessionPicker.ensure()
		i := slices.IndexFunc(app.SessionPicker.Filtered, func(it PickerItem) bool { return it.ID == id })
		if i < 0 {
			t.Fatalf("the picker does not list %s", id)
		}
		app.SessionPicker.Cursor = i
	}
	press := func(msg tea.KeyPressMsg) {
		t.Helper()
		_, cmd := app.Client.Update(msg)
		pickerActionsSettle(t, app, cmd)
	}
	ctrl := func(code rune) { press(tea.KeyPressMsg{Code: code, Mod: tea.ModCtrl}) }
	listedSession := func(id string) (daemon.Session, bool) {
		i := slices.IndexFunc(app.Sessions, func(s daemon.Session) bool { return s.ID == id })
		if i < 0 {
			return daemon.Session{}, false
		}
		return app.Sessions[i], true
	}

	pick("pinned")
	ctrl('s')
	if pinned, ok := fake.config("pinned")["preferences"].(map[string]any)["pinned"].(bool); !ok || !pinned {
		t.Fatalf("ctrl+s did not pin the listed session: %v", fake.config("pinned")["preferences"].(map[string]any)["pinned"])
	}
	if s, _ := listedSession("pinned"); !s.Pinned {
		t.Fatal("the picker did not show the pin")
	}

	pick("renamed")
	ctrl('r')
	for _, r := range "listed-rename" {
		app.Client.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	if name := fake.config("renamed")["name"]; name != "listed-rename" {
		t.Fatalf("ctrl+r did not rename the listed session: %v", name)
	}
	if s, _ := listedSession("renamed"); s.Title != "listed-rename" {
		t.Fatalf("the picker shows title %q", s.Title)
	}

	pick("archived")
	ctrl('a')
	if archived, ok := fake.config("archived")["preferences"].(map[string]any)["archived"].(bool); !ok || !archived {
		t.Fatalf("ctrl+a did not archive the listed session: %v", fake.config("archived")["preferences"].(map[string]any)["archived"])
	}
	if slices.ContainsFunc(app.SessionPicker.Filtered, func(it PickerItem) bool { return it.ID == "archived" }) {
		t.Fatal("the archived session is still listed")
	}

	// deletion is offered from the archive
	pick("archive")
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	pick("archived")
	ctrl('d')
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	if !slices.Contains(fake.deleted, "archived") {
		t.Fatalf("ctrl+d did not delete the archived session; requests %v", fake.requests)
	}
	if _, ok := listedSession("archived"); ok {
		t.Fatal("the picker still lists the deleted session")
	}
}
