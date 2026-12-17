package acp

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

// /mcp-sign-in signs in to the editor's HTTP server it names, or with no name
// to the only one that needs a sign-in; it never picks a stdio server, one
// the editor gave its credentials, or one albedo does not sign in to here,
// whose answer says why, and with no name and anything but one server
// needing a sign-in it starts none.
func TestMCPSignInPicksTheNamedServerOrTheOnlyOneNeedingIt(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		states := []string{"stdio", "editor", "none", "needs_sign_in", "signed_in", "unavailable"}
		count := rapid.IntRange(0, 4).Draw(t, "count")
		servers := make([]protocol.ACPMCPServerState, count)
		for i := range servers {
			state := rapid.SampledFrom(states).Draw(t, "state")
			server := protocol.ACPMCPServerState{Name: string(rune('a' + i)), Kind: "http"}
			switch state {
			case "stdio":
				server.Kind = "stdio"
			case "editor":
			case "unavailable":
				server.Auth = &protocol.ACPMCPServerAuth{State: state, Reason: new("albedo signs in to a plain-http server only on this machine")}
			default:
				server.Auth = &protocol.ACPMCPServerAuth{State: state}
			}
			servers[i] = server
		}
		name := rapid.SampledFrom([]string{"", "a", "b", "z"}).Draw(t, "name")
		chosen, answer := signInTarget(servers, name)
		needing := slices.IndexFunc(servers, func(s protocol.ACPMCPServerState) bool {
			return s.Auth != nil && s.Auth.State == "needs_sign_in"
		})
		switch {
		case chosen != nil && answer != "":
			t.Fatalf("both a server and an answer: %v %q", chosen, answer)
		case chosen == nil && answer == "":
			t.Fatal("neither a server nor an answer")
		case chosen != nil && (chosen.Auth == nil || chosen.Auth.State == "unavailable"):
			t.Fatalf("chose %q, which does not sign in through albedo", chosen.Name)
		case chosen == nil && name != "" && slices.ContainsFunc(servers, func(s protocol.ACPMCPServerState) bool {
			return s.Name == name && s.Auth != nil && s.Auth.State == "unavailable"
		}) && !strings.Contains(answer, "only on this machine"):
			t.Fatalf("asked for %q, which albedo does not sign in to here, and answered %q", name, answer)
		case chosen != nil && name != "" && chosen.Name != name:
			t.Fatalf("asked for %q, chose %q", name, chosen.Name)
		case chosen != nil && name == "" && (chosen.Auth.State != "needs_sign_in" || countNeeding(servers) != 1):
			t.Fatalf("chose %q without a name among %v", chosen.Name, servers)
		case chosen == nil && name == "" && countNeeding(servers) == 1:
			t.Fatalf("did not choose %q, the only server needing a sign-in", servers[needing].Name)
		}
	})
}

func countNeeding(servers []protocol.ACPMCPServerState) int {
	count := 0
	for _, server := range servers {
		if server.Auth != nil && server.Auth.State == "needs_sign_in" {
			count++
		}
	}
	return count
}

// The editor hears /mcp-sign-in among the adapter's commands. Running it
// starts the daemon's sign-in for the editor's server that needs one, by the
// session and the server's name, and answers as agent text with the
// authorization URL, the server's origin and its issuer, without a turn and
// without sending the daemon the server's URL or the editor its header value.
// With nothing needing a sign-in, it says so.
func TestMCPSignInAnswersWithTheAuthorizationLink(t *testing.T) {
	d := newFakeDaemon(t)
	issuer := "https://auth.example"
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": issuer, "reason": "the server asks you to sign in", "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unavailable", "kind": "sign_in", "reason": "the server asks you to sign in"}},
	}
	e := startEditor(t, d.start())
	e.initialize()
	url := "https://docs.example/mcp?tenant=" + strings.Repeat("a", 2048-len("https://docs.example/mcp?tenant="))
	server := map[string]any{"type": "http", "name": "docs", "url": url, "headers": []any{map[string]any{"name": "X-Editor-Secret", "value": "editor-header-secret"}}}
	session := e.result(e.request("session/new", map[string]any{"cwd": workspace, "mcpServers": []any{server}}))["sessionId"].(string)
	e.waitFor("the sign-in command", func(message map[string]any) bool {
		params, _ := message["params"].(map[string]any)
		update, _ := params["update"].(map[string]any)
		commands, _ := update["availableCommands"].([]any)
		return slices.ContainsFunc(commands, func(command any) bool {
			fields, _ := command.(map[string]any)
			return fields["name"] == mcpSignInCommand
		})
	})

	if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in"))); reason != "end_turn" {
		t.Fatalf("stop reason %q", reason)
	}
	answer := e.chunks(session, "agent_message_chunk")
	for _, want := range []string{"https://auth.example/authorize?client_id=albedo", "https://docs.example", issuer, "for workspace " + workspace} {
		if !strings.Contains(answer, want) {
			t.Fatalf("the answer %q lacks %q", answer, want)
		}
	}
	d.mu.Lock()
	logins := slices.Clone(d.logins)
	requests := slices.Clone(d.requests)
	d.mu.Unlock()
	if len(logins) != 1 || logins[0]["server"] != "docs" || logins[0]["flow"] != "browser" || !slices.ContainsFunc(requests, func(request string) bool {
		return strings.HasPrefix(request, "PUT /sessions/"+session+"/acp-mcp-sign-ins/")
	}) {
		t.Fatalf("logins %v after %q", logins, requests)
	}
	inputs := slices.ContainsFunc(requests, func(request string) bool { return strings.Contains(request, "/inputs/") })
	if inputs {
		t.Fatal("the sign-in ran a turn")
	}
	e.mu.Lock()
	sent, err := json.Marshal(e.messages)
	e.mu.Unlock()
	if err != nil || strings.Contains(string(sent), "editor-header-secret") {
		t.Fatalf("the editor was sent its header value: %v", err)
	}

	d.mu.Lock()
	d.editorServers = nil
	d.mu.Unlock()
	if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in"))); reason != "end_turn" {
		t.Fatalf("stop reason %q", reason)
	}
	if !strings.Contains(e.chunks(session, "agent_message_chunk"), "No MCP server from the editor needs a sign-in.") {
		t.Fatalf("nothing said that no server needs a sign-in")
	}
}

// /mcp-sign-in takes its server after any whitespace and only as the whole
// prompt: a longer word that starts with the command is an ordinary prompt.
func TestMCPSignInReadsTheServerAfterAnyWhitespace(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		name := rapid.StringMatching(`[A-Za-z0-9_-]{0,64}`).Draw(t, "name")
		gap := rapid.SliceOfN(rapid.SampledFrom([]rune{' ', '\t', '\n', '\r', '\v', '\f'}), 1, 4).Draw(t, "gap")
		trailing := rapid.SliceOfN(rapid.SampledFrom([]rune{' ', '\t', '\n'}), 0, 2).Draw(t, "trailing")
		block, _ := json.Marshal(map[string]string{"type": "text", "text": mcpSignInPrompt + string(gap) + name + string(trailing)})
		if got, ok := localCommand([]json.RawMessage{block}, mcpSignInPrompt); !ok || got != name {
			t.Fatalf("read %q, %v from %s", got, ok, block)
		}
		joined, _ := json.Marshal(map[string]string{"type": "text", "text": mcpSignInPrompt + "x" + name})
		if _, ok := localCommand([]json.RawMessage{joined}, mcpSignInPrompt); ok {
			t.Fatalf("read a command from %s", joined)
		}
	})
}

// A failed sign-in answers with a sentence of albedo's own, which a refusal's
// code may choose: neither the daemon's detail nor a Go error, either of
// which may carry a URL, reaches the editor.
func TestMCPSignInFailuresNeverShowTheirDetail(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	serverURL := "https://docs.example/mcp?tenant=hidden"
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	for _, refusal := range []struct {
		code, answer string
		status       int
	}{
		{"editor_mcp_server_unknown", `MCP server "docs" is not one this editor supplied.`, http.StatusNotFound},
		{"overlay_reattach_required", "albedo lost this session's MCP servers in a restart", http.StatusConflict},
		{"", `albedo could not start the sign-in for MCP server "docs"`, 0},
	} {
		d.mu.Lock()
		d.signIn = func(w http.ResponseWriter, _ *http.Request) bool {
			if refusal.status == 0 {
				connection, _, err := w.(http.Hijacker).Hijack()
				if err == nil {
					_ = connection.Close()
				}
				return true
			}
			testwire.WriteProblem(w, refusal.status, refusal.code, "nothing serves "+serverURL)
			return true
		}
		d.mu.Unlock()
		before := len(e.chunks(session, "agent_message_chunk"))
		if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in docs"))); reason != "end_turn" {
			t.Fatalf("stop reason %q", reason)
		}
		answer := e.chunks(session, "agent_message_chunk")[before:]
		if !strings.Contains(answer, refusal.answer) || strings.Contains(answer, "tenant") || strings.Contains(answer, "127.0.0.1") {
			t.Fatalf("%s answered %q", refusal.code, answer)
		}
	}
}

// A sign-in the daemon ended as it started, as a refused client
// registration does, is answered with the daemon's reason, never an empty
// link.
func TestMCPSignInThatCouldNotStartSaysWhy(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	reason := "client registration was refused (invalid_client_metadata)"
	d.signIn = func(w http.ResponseWriter, r *http.Request) bool {
		id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		w.Header().Set("ETag", `"login-failed"`)
		writeJSON(w, 201, map[string]any{"id": id, "provider": "mcp-editor:https://docs.example", "url": nil, "expires_at": "2026-10-04T00:00:00Z", "state": "failed", "instructions": nil, "progress": "", "accounts": []any{}, "failure": map[string]any{"code": "failed", "detail": reason}})
		return true
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	if stop := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in docs"))); stop != "end_turn" {
		t.Fatalf("stop reason %q", stop)
	}
	answer := e.chunks(session, "agent_message_chunk")
	if !strings.Contains(answer, reason) || strings.Contains(answer, "Open this link") {
		t.Fatalf("a sign-in that could not start answered %q", answer)
	}
}

// /mcp-sign-in is the session's activity, as /compact is: while it runs a
// prompt is refused and /compact waits for it, session/cancel stops its
// request and answers it cancelled with nothing else, and session/close waits
// for that answer, after which nothing reaches the editor for the session.
func TestMCPSignInRunsAsTheSessionsActivity(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	entered, stopped := make(chan struct{}, 1), make(chan struct{}, 1)
	release := make(chan struct{})
	d.signIn = func(_ http.ResponseWriter, r *http.Request) bool {
		entered <- struct{}{}
		select {
		case <-release:
			return false
		case <-r.Context().Done():
			stopped <- struct{}{}
			return true
		}
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	// The session's commands and plan arrive on their own, the plan last;
	// what the sign-ins send is counted after them.
	e.waitFor("the session's plan", func(message map[string]any) bool {
		params, _ := message["params"].(map[string]any)
		update, _ := params["update"].(map[string]any)
		return params["sessionId"] == session && update["sessionUpdate"] == "plan"
	})
	await := func(signal <-chan struct{}, what string) {
		t.Helper()
		select {
		case <-signal:
		case <-time.After(10 * time.Second):
			t.Fatalf("the sign-in never %s", what)
		}
	}

	signIn := e.prompt(session, "/mcp-sign-in")
	await(entered, "started")
	e.refusal(e.response(e.prompt(session, "while signing in")), -32602, "busy")
	compact := e.prompt(session, "/compact")
	close(release)
	if reason := e.stopReason(e.response(signIn)); reason != "end_turn" {
		t.Fatalf("the sign-in answered %q", reason)
	}
	e.response(compact)
	if e.answerIndex(compact) < e.answerIndex(signIn) {
		t.Fatal("/compact ran before the sign-in it waited for was answered")
	}

	release = make(chan struct{})
	before := len(e.updates(session))
	cancelled := e.prompt(session, "/mcp-sign-in docs")
	await(entered, "started")
	e.notify("session/cancel", map[string]any{"sessionId": session})
	await(stopped, "stopped")
	if reason := e.stopReason(e.response(cancelled)); reason != "cancelled" {
		t.Fatalf("the cancelled sign-in answered %q", reason)
	}

	closing := e.prompt(session, "/mcp-sign-in docs")
	await(entered, "started")
	closed := e.send("session/close", map[string]any{"sessionId": session})
	await(stopped, "stopped")
	if reason := e.stopReason(e.response(closing)); reason != "cancelled" {
		t.Fatalf("the sign-in the close stopped answered %q", reason)
	}
	e.result(e.response(closed))
	if e.answerIndex(closed) < e.answerIndex(closing) {
		t.Fatal("the close answered before the sign-in it stopped")
	}
	if updates := e.updates(session)[before:]; len(updates) != 0 {
		t.Fatalf("a stopped sign-in told the editor %v", updates)
	}
}

// answerIndex is where the response to id stands among the messages.
func (e *fakeEditor) answerIndex(id float64) int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return slices.IndexFunc(e.messages, func(message map[string]any) bool {
		return message["id"] == id && message["method"] == nil
	})
}

// /mcp-sign-out <server> drops the sign-in the editor's server uses, by the
// session and the server's name, and says which workspace lost it. Without a
// name it asks for one, and a refusal answers with albedo's own sentence.
func TestMCPSignOutDropsTheWorkspacesSignIn(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "signed_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": true}, "availability": map[string]any{"state": "open", "kind": nil, "reason": nil}},
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	signOut := "DELETE /sessions/" + session + "/acp-mcp-servers/docs/sign-in"
	answer := func(prompt string) string {
		t.Helper()
		before := len(e.chunks(session, "agent_message_chunk"))
		if reason := e.stopReason(e.response(e.prompt(session, prompt))); reason != "end_turn" {
			t.Fatalf("%s answered %q", prompt, reason)
		}
		return e.chunks(session, "agent_message_chunk")[before:]
	}

	if text := answer("/mcp-sign-out"); !strings.Contains(text, "/mcp-sign-out <server>") || d.count(signOut) != 0 {
		t.Fatalf("without a name: %q", text)
	}
	if text := answer("/mcp-sign-out\tdocs"); !strings.Contains(text, `Signed out of MCP server "docs"`) || !strings.Contains(text, "for workspace "+workspace) || d.count(signOut) != 1 {
		t.Fatalf("signing out answered %q after %d sign-outs", text, d.count(signOut))
	}
	d.mu.Lock()
	d.signOut = func(w http.ResponseWriter) {
		testwire.WriteProblem(w, http.StatusConflict, "overlay_reattach_required", "nothing holds https://docs.example/mcp?tenant=hidden")
	}
	d.mu.Unlock()
	if text := answer("/mcp-sign-out docs"); !strings.Contains(text, "albedo lost this session's MCP servers in a restart") || strings.Contains(text, "tenant") {
		t.Fatalf("a refused sign-out answered %q", text)
	}
}
