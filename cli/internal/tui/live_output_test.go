package tui

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strconv"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// /live-output reads and saves the session's own choice under the validator
// the last save returned, and names the shared mode while the session follows it.
func TestLiveOutputCommandSavesTheSessionChoice(t *testing.T) {
	var live any
	var bodies []string
	revision := 1
	etag := func() string { return `"revision-` + strconv.Itoa(revision) + `"` }
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		configuration := testwire.Configuration("s")
		value := configuration["value"].(map[string]any)
		switch {
		case r.URL.Path == "/settings/ui":
			w.Header().Set("ETag", `"ui-a"`)
			_ = json.NewEncoder(w).Encode(map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}, "live_output": "capped"})
		case r.Method == http.MethodGet:
			value["live_output"] = live
			w.Header().Set("ETag", etag())
			_ = json.NewEncoder(w).Encode(value)
		case r.Header.Get("If-Match") != etag():
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "stale")
		default:
			body, _ := io.ReadAll(r.Body)
			bodies = append(bodies, string(body))
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			live, value["live_output"] = patch["live_output"], patch["live_output"]
			revision++
			configuration["etag"] = etag()
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		}
	})
	session := daemon.Session{ID: "s", Workspace: "/work", ETag: etag()}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	for _, step := range []struct{ args, message string }{
		{"off", "live output: off (this session)"},
		{"", "live output: off (this session)"},
		{"stream", "live output: stream (this session)"},
		{"default", "live output: capped (default)"},
		{"", "live output: capped (default)"},
	} {
		app.CommandGen++
		msg, ok := app.executeCommandCmd("/live-output", step.args, app.CommandGen)().(commandExecutedMsg)
		if !ok || msg.Err != nil || msg.Message != step.message {
			t.Fatalf("/live-output %s: %+v", step.args, msg)
		}
		app.handleCommandExecutedMsg(msg)
		if app.ActiveSession.ETag != etag() {
			t.Fatalf("/live-output %s left validator %s, daemon holds %s", step.args, app.ActiveSession.ETag, etag())
		}
	}
	if want := []string{`{"live_output":"off"}`, `{"live_output":"stream"}`, `{"live_output":null}`}; !slices.Equal(bodies, want) {
		t.Fatalf("patches %q, want %q", bodies, want)
	}
}

// The default choice in the /live-output menu names the shared mode the
// daemon last acknowledged.
func TestLiveOutputMenuNamesTheSharedMode(t *testing.T) {
	session := daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Chat.CommandMenu.SetCatalog([]daemon.SessionCommand{{Name: "/live-output", Arguments: []daemon.CommandArgument{{Name: "live_output", Choices: []string{"stream", "capped", "off", "default"}}}}})
	app.ApplyUI(daemon.UIPreferences{LiveOutput: "off", ETag: `"ui-b"`})
	matches := app.Chat.CommandMenu.Matches("/live-output d", len("/live-output d"))
	if len(matches) != 1 || matches[0].Description != "follow the settings: off" {
		t.Fatalf("default reads %+v", matches)
	}
}
