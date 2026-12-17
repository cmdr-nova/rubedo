// These tests run the adapter against fakeDaemon over its real HTTP client.
// They replaced end-to-end cases of e2e/scenarios/clients/acp_test.py whose daemon side is
// generic (session creation, listing, paging) or whose failure a live daemon
// cannot schedule on cue; the daemon's own rules are checked in its tests.
package acp

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

const workspace = "/work"

// A home without a default provider answers session/new with the login
// instruction, creates nothing, and leaves the connection usable.
// Replaces AcpNoProviderTests.
func TestNewSessionWithoutAProviderAsksForLoginAndStaysUsable(t *testing.T) {
	d := newFakeDaemon(t)
	d.noProvider = true
	e := startEditor(t, d.start())
	e.initialize()
	for range 2 {
		failure := e.refusal(e.request("session/new", map[string]any{"cwd": workspace, "mcpServers": []any{}}), -32000, "provider_missing")
		if instruction := failure["data"].(map[string]any)["instruction"]; !strings.Contains(fmt.Sprint(instruction), "albedo login") {
			t.Fatalf("instruction %q does not name albedo login", instruction)
		}
		e.initialize()
	}
	if created := d.count("PUT /sessions/"); created != 0 {
		t.Fatalf("a refused session/new created %d sessions", created)
	}
}

// A prompt whose cancel was sent answers cancelled even when the daemon stops
// before the turn ends; the next prompt needs a resume, and after it the
// session works. Replaces
// AcpCancelTests.cancel_still_returns_cancelled_when_the_daemon_crashes.
func TestCancelledPromptAnswersCancelledWhenTheDaemonStops(t *testing.T) {
	d := newFakeDaemon(t)
	cancels := make(chan struct{}, 1)
	d.input = func(current *fakeSession, id string, _ []byte, w http.ResponseWriter) {
		acceptInput(w, current, id)
		w.(http.Flusher).Flush()
		go d.startTurn(current, id, "run-"+id)
	}
	// The tool ignores the interrupt, as one that traps SIGINT does.
	d.cancel = func(current *fakeSession, id string, w http.ResponseWriter) {
		input := testwire.Input(current.id, id, "acp_prompt", "committed")
		writeJSON(w, 200, map[string]any{"result": "interrupt_requested", "input": input})
		cancels <- struct{}{}
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	pending := e.prompt(session, "hold through cancel")
	e.waitUntil("the prompt's admission", func() bool { return d.count("PUT /sessions/"+session+"/inputs/") == 1 })
	e.notify("session/cancel", map[string]any{"sessionId": session})
	<-cancels
	e.waitUntil("the session stream", func() bool { return d.subscribed(session) })
	d.crash()
	if reason := e.stopReason(e.response(pending)); reason != "cancelled" {
		t.Fatalf("cancelled prompt answered %q after the daemon stopped", reason)
	}
	e.refusal(e.response(e.prompt(session, "before resume")), -32603, "observation_uncertain")
	e.result(e.request("session/resume", attachParams(session)))
	d.input = nil
	if reason := e.stopReason(e.response(e.prompt(session, "after resume"))); reason != "end_turn" {
		t.Fatalf("prompt after resume answered %q", reason)
	}
}

// A load whose reattach the daemon refuses leaves the adapter's session in
// place; the daemon refuses its next input with a resume remedy, which the
// editor sees, and a resume that succeeds recovers it. Replaces
// AcpMcpTests.prompt_after_failed_reattach_returns_the_resume_remedy.
func TestPromptAfterAFailedReattachCarriesTheResumeRemedy(t *testing.T) {
	d := newFakeDaemon(t)
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	if reason := e.stopReason(e.response(e.prompt(session, "warm"))); reason != "end_turn" {
		t.Fatalf("first prompt answered %q", reason)
	}
	remedy := "the installed editor MCP overlay requires a reload; resume from the editor to retry"
	d.attach = func(_ *fakeSession, _ string, w http.ResponseWriter) bool {
		testwire.WriteProblem(w, http.StatusServiceUnavailable, "overlay_installed_reload_failed", "the overlay could not be reloaded")
		return true
	}
	d.input = func(_ *fakeSession, _ string, _ []byte, w http.ResponseWriter) {
		testwire.WriteProblem(w, http.StatusConflict, "overlay_installed_reload_failed", remedy)
	}
	e.refusal(e.request("session/load", attachParams(session)), -32603, "overlay_installed_reload_failed")
	failure := e.refusal(e.response(e.prompt(session, "must be refused")), -32603, "observation_uncertain")
	if !strings.Contains(fmt.Sprint(failure["message"]), "resume from the editor") {
		t.Fatalf("refused prompt lost the daemon's remedy: %v", failure)
	}
	// The refused session admits nothing more until it is resumed.
	inputs := d.count("PUT /sessions/" + session + "/inputs/")
	e.refusal(e.response(e.prompt(session, "still refused")), -32603, "observation_uncertain")
	if d.count("PUT /sessions/"+session+"/inputs/") != inputs {
		t.Fatal("a lost session submitted another prompt")
	}
	d.attach, d.input = nil, nil
	e.result(e.request("session/resume", attachParams(session)))
	if reason := e.stopReason(e.response(e.prompt(session, "recovered"))); reason != "end_turn" {
		t.Fatalf("prompt after resume answered %q", reason)
	}
}

// An idle editor that lost its stream reattaches on its next prompt only if
// history did not move meanwhile. Another editor holding the session refuses
// it; after that editor ran a turn, the prompt asks for a load, which then
// replays the other editor's turn. Replaces
// AcpRestartTests.reconnect_requires_load_after_another_editor_changes_history.
func TestReconnectRequiresALoadAfterAnotherEditorChangedHistory(t *testing.T) {
	d := newFakeDaemon(t)
	connect := d.start()
	first := startEditor(t, connect)
	first.initialize()
	session := first.newSession()
	first.waitUntil("the session stream", func() bool { return d.subscribed(session) })
	// A daemon restart ends the stream of the idle session and its lease. A
	// prompt sent before the adapter reads that loss is admitted to the dead
	// stream and fails with it (robot-docs/acp.md), so wait for the loss.
	d.crash()
	first.noted("while idle; the next prompt reattaches")
	second := startEditor(t, connect)
	second.initialize()
	second.result(second.request("session/resume", attachParams(session)))
	first.refusal(first.response(first.prompt(session, "while held")), -32602, "attachment_held")
	if reason := second.stopReason(second.response(second.prompt(session, "other editor"))); reason != "end_turn" {
		t.Fatalf("other editor's prompt answered %q", reason)
	}
	second.result(second.request("session/close", map[string]any{"sessionId": session}))
	first.refusal(first.response(first.prompt(session, "with stale history")), -32603, "observation_uncertain")
	if inputs := d.count("PUT /sessions/" + session + "/inputs/"); inputs != 1 {
		t.Fatalf("stale editor submitted: %d inputs", inputs)
	}
	if holder := d.session(session).holder; holder != "" {
		t.Fatal("a refused reconnect kept the attachment")
	}
	first.result(first.request("session/load", attachParams(session)))
	if replayed := first.chunks(session, "user_message_chunk"); !strings.Contains(replayed, "other editor") {
		t.Fatalf("load replayed %q, not the other editor's turn", replayed)
	}
	if reason := first.stopReason(first.response(first.prompt(session, "after load"))); reason != "end_turn" {
		t.Fatalf("prompt after load answered %q", reason)
	}
}

// session/list asks the daemon for one filtered page of ACP sessions, maps
// its rows and cursor, refuses a bad cursor or a relative cwd, and never
// attaches. Paging itself is the daemon's session collection. Replaces
// AcpLoadTests.list_filters_pages_and_rejects_bad_cursor_without_attaching.
func TestListMapsOneFilteredPageWithoutAttaching(t *testing.T) {
	d := newFakeDaemon(t)
	var queries []string
	var mu sync.Mutex
	row := func(id, name string) map[string]any {
		snapshot := testwire.Session(id, testwire.GenerationA, 0)
		snapshot["workspace"], snapshot["name"] = workspace, name
		snapshot["activity_at"] = "2026-10-03T00:00:00Z"
		return snapshot
	}
	d.list = func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		queries = append(queries, r.URL.RawQuery)
		mu.Unlock()
		switch r.URL.Query().Get("next") {
		case "":
			writeJSON(w, 200, map[string]any{"items": []any{row("01a0fcea-2b00-7000-8000-000000000001", "first")}, "next": "page-two"})
		case "page-two":
			writeJSON(w, 200, map[string]any{"items": []any{row("01a0fcea-2b00-7000-8000-000000000002", "second")}, "next": nil})
		default:
			testwire.WriteProblem(w, http.StatusBadRequest, "invalid_request", "invalid page token")
		}
	}
	e := startEditor(t, d.start())
	e.initialize()
	first := e.result(e.request("session/list", map[string]any{"cwd": workspace}))
	if first["nextCursor"] != "page-two" {
		t.Fatalf("first page cursor %v", first["nextCursor"])
	}
	second := e.result(e.request("session/list", map[string]any{"cwd": workspace, "cursor": "page-two"}))
	var listed []string
	for _, page := range []map[string]any{first, second} {
		for _, raw := range page["sessions"].([]any) {
			item := raw.(map[string]any)
			if item["cwd"] != workspace || item["updatedAt"] != "2026-10-03T00:00:00Z" {
				t.Fatalf("row lost its workspace or activity: %v", item)
			}
			listed = append(listed, item["sessionId"].(string)+"="+item["title"].(string))
		}
	}
	if want := []string{"01a0fcea-2b00-7000-8000-000000000001=first", "01a0fcea-2b00-7000-8000-000000000002=second"}; !slices.Equal(listed, want) {
		t.Fatalf("listed %v, want %v", listed, want)
	}
	if _, more := second["nextCursor"]; more && second["nextCursor"] != nil {
		t.Fatalf("last page has a cursor: %v", second["nextCursor"])
	}
	e.refusal(e.request("session/list", map[string]any{"cursor": "invalid"}), -32602, "invalid_request")
	e.refusal(e.request("session/list", map[string]any{"cwd": "relative"}), -32602, "invalid_params")
	mu.Lock()
	defer mu.Unlock()
	if len(queries) != 3 {
		t.Fatalf("daemon list requests %v", queries)
	}
	for _, query := range queries[:2] {
		if !strings.Contains(query, "acp=true") || !strings.Contains(query, "workspace=%2Fwork") || !strings.Contains(query, "limit=50") {
			t.Fatalf("list query %q is not one filtered ACP page", query)
		}
	}
	if attached := d.count("PUT /sessions/"); attached != 0 {
		t.Fatalf("listing attached %d sessions", attached)
	}
}

// replayRow is one history entry: entries of one provider row share a
// position, so a page can end between them.
type replayRow struct {
	kind, text string
	position   int64
}

// session/load replays durable history and then the live turn it captured,
// each entry exactly once, wherever the history pages end and whenever the
// turn's commits land during the load. Entries at or before the attachment's
// history cutoff come only from history; later ones only from the stream.
// Replaces AcpLoadTests.load_keeps_answer_when_page_ends_inside_provider_row
// and AcpLoadTests.commit_racing_load_is_delivered_exactly_once.
func TestLoadReplaysEveryEntryOnceWhereverPagesEndAndCommitsLand(t *testing.T) {
	d := newFakeDaemon(t)
	var mu sync.Mutex
	type script struct {
		run string
		// live[i] are the turn's commits published before history page i;
		// the last slot lands after the load has answered.
		live  [][]replayRow
		pages []int
	}
	scripts := map[string]*script{}
	d.attach = func(current *fakeSession, token string, w http.ResponseWriter) bool {
		mu.Lock()
		plan := scripts[current.id]
		mu.Unlock()
		d.mu.Lock()
		current.holder = token
		attachment := d.attachment(current)
		attachment["active_turn"] = map[string]any{"turn_id": plan.run, "acp_input_id": nil}
		d.mu.Unlock()
		writeJSON(w, 200, attachment)
		return true
	}
	land := func(current *fakeSession, plan *script, rows []replayRow) {
		for _, row := range rows {
			entry := d.commitAt(current, row.kind, row.text, row.position, plan.run)
			d.publish(current, messageNotice(entry))
		}
	}
	d.history = func(current *fakeSession, w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("after") != "" {
			d.servePages(current, w, r)
			return
		}
		mu.Lock()
		plan := scripts[current.id]
		mu.Unlock()
		page := 0
		start := 0
		if next := r.URL.Query().Get("next"); next != "" {
			_, _ = fmt.Sscanf(next, "%d:%d", &page, &start)
		}
		mu.Lock()
		var landing []replayRow
		if page < len(plan.live) {
			landing, plan.live[page] = plan.live[page], nil
		}
		mu.Unlock()
		land(current, plan, landing)
		d.mu.Lock()
		rows := slices.Clone(current.rows)
		d.mu.Unlock()
		size := len(rows)
		if page < len(plan.pages) {
			size = plan.pages[page]
		}
		end := min(len(rows), start+size)
		result := historyPage(rows[start:end], end, len(rows))
		if end < len(rows) {
			result["newer"] = fmt.Sprintf("%d:%d", page+1, end)
		}
		writeJSON(w, 200, result)
	}
	e := startEditor(t, d.start())
	e.initialize()
	cases := 0
	property.Check(t, func(rt *rapid.T) {
		cases++
		id := fmt.Sprintf("01a0fcea-2b00-7000-8000-%012d", cases)
		texts := rapid.SampledFrom([]string{"same", "雪", "a\nb", "\"quoted\"", "x"})
		var rows []replayRow
		position := int64(0)
		for range rapid.IntRange(0, 8).Draw(rt, "provider rows") {
			position++
			if rapid.Bool().Draw(rt, "user") {
				rows = append(rows, replayRow{"user", texts.Draw(rt, "text"), position})
				position++
			}
			for _, kind := range []string{"thinking", "assistant"} {
				if rapid.Bool().Draw(rt, kind) {
					rows = append(rows, replayRow{kind, texts.Draw(rt, "text"), position})
				}
			}
		}
		cut := rapid.IntRange(0, len(rows)).Draw(rt, "cutoff")
		// The cutoff is a position: it never splits one provider row.
		for cut > 0 && cut < len(rows) && rows[cut].position == rows[cut-1].position {
			cut++
		}
		history, live := rows[:cut], rows[cut:]
		// The live turn's output is never the user's: the stream does not echo
		// a prompt.
		live = slices.DeleteFunc(slices.Clone(live), func(row replayRow) bool { return row.kind == "user" })
		plan := &script{run: "run-" + id, pages: rapid.SliceOfN(rapid.IntRange(1, 4), 1, 12).Draw(rt, "page sizes")}
		plan.live = make([][]replayRow, len(plan.pages)+1)
		for _, row := range live {
			slot := rapid.IntRange(0, len(plan.live)-1).Draw(rt, "commit lands before page")
			plan.live[slot] = append(plan.live[slot], row)
		}
		// Commits land in order: a later slot never holds an earlier row.
		var ordered []replayRow
		for _, slot := range plan.live {
			ordered = append(ordered, slot...)
		}
		slices.SortStableFunc(ordered, func(a, b replayRow) int { return int(a.position - b.position) })
		at := 0
		for i := range plan.live {
			n := len(plan.live[i])
			plan.live[i] = ordered[at : at+n]
			at += n
		}
		mu.Lock()
		scripts[id] = plan
		mu.Unlock()
		current := d.add(id, workspace)
		for _, row := range history {
			d.commitAt(current, row.kind, row.text, row.position, "")
		}

		e.result(e.request("session/load", attachParams(id)))
		// Commits for pages the load never read land after it answered.
		mu.Lock()
		remaining := slices.Concat(plan.live...)
		mu.Unlock()
		land(current, plan, remaining)
		d.publish(current, map[string]any{"type": "turn_completed", "data": map[string]any{"run_id": plan.run, "state": "completed", "input_ids": []string{}, "input_count": 0, "truncated": false}})
		want := map[string]string{}
		for _, row := range append(slices.Clone(history), live...) {
			want[row.kind] += row.text
		}
		kinds := map[string]string{"user": "user_message_chunk", "thinking": "agent_thought_chunk", "assistant": "agent_message_chunk"}
		// Wait for the last live commit; a missing one fails below.
		e.within(10*time.Second, func() bool {
			return e.chunks(id, kinds["assistant"]) == want["assistant"] && e.chunks(id, kinds["thinking"]) == want["thinking"]
		})
		for kind, update := range kinds {
			if got := e.chunks(id, update); got != want[kind] {
				rt.Fatalf("%s replay %q, want %q (rows %v, cutoff %d, pages %v)", kind, got, want[kind], rows, cut, plan.pages)
			}
		}
		e.result(e.request("session/close", map[string]any{"sessionId": id}))
	})
}

// add registers an existing session the adapter can load.
func (d *fakeDaemon) add(id, workspace string) *fakeSession {
	d.mu.Lock()
	defer d.mu.Unlock()
	current := &fakeSession{id: id, workspace: workspace, generation: testwire.GenerationA, ended: make(chan struct{})}
	d.sessions[id] = current
	d.order = append(d.order, id)
	return current
}

// commitAt appends a history row at position, in turn run when it is not
// empty.
func (d *fakeDaemon) commitAt(current *fakeSession, kind, text string, position int64, run string) map[string]any {
	d.mu.Lock()
	defer d.mu.Unlock()
	var turn any
	if run != "" {
		turn = run
	}
	row := map[string]any{
		"id": fmt.Sprintf("entry-%d-%d", position, len(current.rows)), "kind": kind, "phase": nil, "position": position, "created_at": nil,
		"input_id": nil, "turn_id": turn, "content_complete": true, "turn_type": "user",
		"content": []any{map[string]any{"kind": "text", "text": text}}, "tool": nil, "checkpoint_id": nil,
	}
	current.rows = append(current.rows, row)
	return row
}

// fakeDaemon answers the HTTP calls the ACP adapter makes, through
// testwire's OpenAPI checker, so a test drives the real adapter over its
// real daemon client with failures a live daemon cannot be made to produce
// on cue: a refused reattach, a lost attachment, a crash mid-cancel, or a
// history page that ends anywhere. Each test scripts the parts it needs
// through the hooks; the rest answers as an idle daemon with one provider.
type fakeDaemon struct {
	t        *testing.T
	sessions map[string]*fakeSession
	// attach answers PUT /acp-attachment before the default; return false to
	// fall through.
	attach func(session *fakeSession, token string, w http.ResponseWriter) bool
	// input answers PUT /inputs/{id}; nil runs a completed turn that says
	// "ok" and records the prompt in history.
	input func(session *fakeSession, id string, body []byte, w http.ResponseWriter)
	// cancel answers POST /inputs/{id}/cancel; nil answers cancelled.
	cancel func(session *fakeSession, id string, w http.ResponseWriter)
	// history answers GET /history; nil serves the session's rows in pages
	// of up to the requested limit.
	history func(session *fakeSession, w http.ResponseWriter, r *http.Request)
	// list answers GET /sessions; nil pages the sessions in creation order.
	list  func(w http.ResponseWriter, r *http.Request)
	order []string
	// requests records "METHOD path" for every exchange, in arrival order.
	requests   []string
	mu         sync.Mutex
	noProvider bool
	// warnings are what every attach answers that its reload warned about.
	warnings []any
	// editorServers are what a session snapshot's acp.mcp_servers says.
	editorServers []any
	// logins records each sign-in's body, in arrival order.
	logins []map[string]any
	// signIn answers PUT /acp-mcp-sign-ins/{login_id} before the default;
	// return false to fall through.
	signIn func(w http.ResponseWriter, r *http.Request) bool
	// signOut answers DELETE /acp-mcp-servers/{name}/sign-in; nil answers
	// 204.
	signOut func(w http.ResponseWriter)
}

type fakeSession struct {
	ended                             chan struct{}
	id, workspace, holder, generation string
	rows                              []map[string]any
	// subscribers receive live event batches for the session's current
	// stream; closing the stream ends every subscription.
	subscribers []chan []map[string]any
	sequence    int64
}

func newFakeDaemon(t *testing.T) *fakeDaemon {
	t.Helper()
	return &fakeDaemon{t: t, sessions: map[string]*fakeSession{}}
}

// start serves the fake and returns a connector for the adapter.
func (d *fakeDaemon) start() Connector {
	server := testwire.NewDaemonWithEvents(d.t, http.HandlerFunc(d.serve), d.follow)
	// Attach as the CLI does, so optional APIs such as the catalog have the
	// server's capabilities.
	conn, err := daemon.Attach(d.t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "fixture-token"}, nil)
	if err != nil {
		d.t.Fatal(err)
	}
	d.t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	// Close every stream before the server waits for its handlers.
	d.t.Cleanup(d.crash)
	service := &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return conn, nil }}
	return AppConnector(service)
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(value); err != nil {
		return
	}
}

const fakeServer = `{"instance_id":"instance-a","protocol":5,"state":"ready","capabilities":{"durable_inputs":1,"session_replay":2,"collection_invalidation":1,"tool_progress":1,"context":1,"catalog":1,"acp_attachment":3,"provider_auth":1},"build":null,"digest":null,"extensions":[],"notices":[]}`

func (d *fakeDaemon) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	d.mu.Lock()
	d.requests = append(d.requests, r.Method+" "+r.URL.Path)
	d.mu.Unlock()
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/"), "/")
	switch {
	case r.URL.Path == "/server":
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, fakeServer)
	case r.URL.Path == "/settings":
		settings := testwire.Settings()
		if !d.noProvider {
			providers := settings["providers"].(map[string]any)
			providers["default_profile"] = "fixture"
			providers["profiles"] = map[string]any{"fixture": map[string]any{"extension": "openai", "endpoint": "http://127.0.0.1:1/v1", "protocol": "chat_completions", "model": "fixture-model", "effort": nil, "image_edge": nil, "account_id": nil, "account_ids": nil, "rotation": "failover", "project": nil, "location": nil, "has_key": true}}
		}
		writeJSON(w, 200, settings)
	case r.URL.Path == "/models":
		writeJSON(w, 200, map[string]any{"items": []any{testwire.Model("fixture-model")}, "next": nil})
	case r.URL.Path == "/sessions" && r.Method == http.MethodGet:
		if d.list != nil {
			d.list(w, r)
			return
		}
		d.listSessions(w, r)
	case len(parts) >= 2 && parts[0] == "sessions":
		d.serveSession(w, r, parts[1], parts[2:], body)
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", "the fake daemon does not serve this route")
	}
}

func (d *fakeDaemon) session(id string) *fakeSession {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.sessions[id]
}

func (d *fakeDaemon) serveSession(w http.ResponseWriter, r *http.Request, id string, rest []string, body []byte) {
	token := r.Header.Get("Albedo-Attachment-Token")
	route := r.Method + " " + strings.Join(rest, "/")
	if r.Method == http.MethodPut && len(rest) == 0 {
		var request struct {
			Workspace string `json:"workspace"`
		}
		_ = json.Unmarshal(body, &request)
		d.mu.Lock()
		current := &fakeSession{id: id, workspace: request.Workspace, holder: token, generation: testwire.GenerationA, ended: make(chan struct{})}
		d.sessions[id] = current
		d.order = append(d.order, id)
		snapshot := d.snapshot(current)
		d.mu.Unlock()
		writeJSON(w, 201, snapshot)
		return
	}
	current := d.session(id)
	if current == nil {
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", "session was not found")
		return
	}
	switch {
	case route == "GET ":
		d.mu.Lock()
		snapshot := d.snapshot(current)
		d.mu.Unlock()
		writeJSON(w, 200, snapshot)
	case route == "PUT acp-attachment":
		if d.attach != nil && d.attach(current, token, w) {
			return
		}
		d.mu.Lock()
		held := current.holder != "" && current.holder != token
		if !held {
			current.holder = token
		}
		attachment := d.attachment(current)
		d.mu.Unlock()
		if held {
			testwire.WriteProblem(w, http.StatusConflict, "attachment_held", "another connection holds this session's attachment")
			return
		}
		writeJSON(w, 200, attachment)
	case route == "POST acp-attachment/renew":
		d.mu.Lock()
		holds := current.holder == token
		d.mu.Unlock()
		if !holds {
			testwire.WriteProblem(w, http.StatusConflict, "attachment_lost", "this connection no longer holds the session's attachment")
			return
		}
		w.WriteHeader(http.StatusNoContent)
	case route == "DELETE acp-attachment":
		d.mu.Lock()
		if current.holder == token {
			current.holder = ""
		}
		d.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	case route == "GET history":
		if d.history != nil {
			d.history(current, w, r)
			return
		}
		d.servePages(current, w, r)
	case r.Method == http.MethodPut && len(rest) == 2 && rest[0] == "inputs":
		if d.input != nil {
			d.input(current, rest[1], body, w)
			return
		}
		d.completeTurn(current, rest[1], promptText(body), w)
	case r.Method == http.MethodPost && len(rest) == 3 && rest[0] == "inputs" && rest[2] == "cancel":
		if d.cancel != nil {
			d.cancel(current, rest[1], w)
			return
		}
		input := testwire.Input(current.id, rest[1], "acp_prompt", "cancelled")
		writeJSON(w, 200, map[string]any{"result": "cancelled", "input": input})
	case route == "GET catalog":
		d.mu.Lock()
		discovery := map[string]any{"revision": "discovery-a", "workspace": current.workspace, "candidates": []any{}, "diagnostics": []any{}, "next": nil}
		d.mu.Unlock()
		writeJSON(w, 200, map[string]any{"native_commands": []any{}, "discovery": discovery, "discovery_failure": nil, "loaded": map[string]any{"revision": nil, "commands": []any{}, "next": nil}})
	case r.Method == http.MethodPut && len(rest) == 2 && rest[0] == "acp-mcp-sign-ins":
		d.mu.Lock()
		signIn := d.signIn
		d.mu.Unlock()
		if signIn != nil && signIn(w, r) {
			return
		}
		d.startLogin(w, rest[1], body)
	case r.Method == http.MethodDelete && len(rest) == 3 && rest[0] == "acp-mcp-servers" && rest[2] == "sign-in":
		d.mu.Lock()
		signOut := d.signOut
		d.mu.Unlock()
		if signOut != nil {
			signOut(w)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	case route == "GET acp-plan":
		writeJSON(w, 200, map[string]any{"items": []any{}})
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", "the fake daemon does not serve this route")
	}
}

// snapshot requires d.mu.
func (d *fakeDaemon) snapshot(current *fakeSession) map[string]any {
	snapshot := testwire.Session(current.id, current.generation, current.sequence)
	snapshot["workspace"] = current.workspace
	snapshot["provider_profile"] = "fixture"
	snapshot["model"] = "fixture-model"
	snapshot["acp"] = map[string]any{"attachment": "attached", "mcp_servers": append([]any{}, d.editorServers...)}
	return snapshot
}

// startLogin records an editor server's sign-in request and answers it
// waiting at an authorization URL, showing its provider by the server's
// origin as the daemon does.
func (d *fakeDaemon) startLogin(w http.ResponseWriter, id string, body []byte) {
	var request map[string]any
	_ = json.Unmarshal(body, &request)
	d.mu.Lock()
	d.logins = append(d.logins, request)
	d.mu.Unlock()
	w.Header().Set("ETag", `"login-a"`)
	writeJSON(w, 201, map[string]any{"id": id, "provider": "mcp-editor:https://docs.example", "url": "https://auth.example/authorize?client_id=albedo", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
}

// attachment requires d.mu.
func (d *fakeDaemon) attachment(current *fakeSession) map[string]any {
	return map[string]any{
		"session_id":        current.id,
		"lease":             map[string]any{"heartbeat_ms": 60_000, "lease_ms": 120_000},
		"active_turn":       nil,
		"history_cutoff":    highWater(current.rows),
		"cursor":            map[string]any{"generation": current.generation, "sequence": current.sequence},
		"pending_input_ids": []any{},
		"output_boundaries": []any{},
		"warnings":          append([]any{}, d.warnings...),
	}
}

func highWater(rows []map[string]any) int64 {
	if len(rows) == 0 {
		return 0
	}
	return rows[len(rows)-1]["position"].(int64)
}

// follow serves one GET /events WebSocket follow for a session.
func (d *fakeDaemon) follow(ctx context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
	if cmd.Type != "session" {
		stream.Fail("invalid_request", "fake daemon serves only session follows")
		return
	}
	current := d.session(cmd.SessionID)
	if current == nil {
		stream.Fail("session_not_found", "session was not found")
		return
	}
	events := make(chan []map[string]any, 64)
	d.mu.Lock()
	current.subscribers = append(current.subscribers, events)
	ended, generation := current.ended, current.generation
	first := map[string]any{"generation": generation, "cursor": current.sequence, "events": []any{}}
	d.mu.Unlock()
	stream.Batch(first)
	for {
		select {
		case batch := <-events:
			d.mu.Lock()
			last := batch[len(batch)-1]["sequence"]
			d.mu.Unlock()
			stream.Batch(map[string]any{"generation": generation, "cursor": last, "events": batch})
		case <-ended:
			// A daemon that stops drops the connection mid-stream.
			stream.Abort()
			return
		case <-ctx.Done():
			return
		}
	}
}

// publish sends events to the session's live subscribers, numbering them.
func (d *fakeDaemon) publish(current *fakeSession, events ...map[string]any) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, event := range events {
		current.sequence++
		event["sequence"] = current.sequence
	}
	for _, subscriber := range current.subscribers {
		subscriber <- events
	}
}

// subscribed reports whether the session has a live stream.
func (d *fakeDaemon) subscribed(id string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.sessions[id] != nil && len(d.sessions[id].subscribers) > 0
}

// crash ends every live stream, as a daemon that stops does, and starts a
// new stream generation for later subscribers.
func (d *fakeDaemon) crash() {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, current := range d.sessions {
		close(current.ended)
		current.ended = make(chan struct{})
		current.subscribers = nil
		current.generation = testwire.GenerationB
		current.sequence = 0
		current.holder = ""
	}
}

// commit appends one durable history row to the session and returns it.
func (d *fakeDaemon) commit(current *fakeSession, kind, text string) map[string]any {
	d.mu.Lock()
	defer d.mu.Unlock()
	position := highWater(current.rows) + 1
	row := map[string]any{
		"id": fmt.Sprintf("entry-%s-%d", current.id[len(current.id)-4:], position), "kind": kind, "phase": nil, "position": position, "created_at": nil,
		"input_id": nil, "turn_id": nil, "content_complete": true, "turn_type": "user",
		"content": []any{map[string]any{"kind": "text", "text": text}}, "tool": nil, "checkpoint_id": nil,
	}
	current.rows = append(current.rows, row)
	return row
}

func promptText(body []byte) string {
	var request struct {
		Blocks []struct {
			Text string `json:"text"`
		} `json:"blocks"`
	}
	_ = json.Unmarshal(body, &request)
	var text strings.Builder
	for _, block := range request.Blocks {
		text.WriteString(block.Text)
	}
	return text.String()
}

// acceptInput answers an admission with an accepted receipt.
func acceptInput(w http.ResponseWriter, current *fakeSession, id string) {
	input := testwire.Input(current.id, id, "acp_prompt", "pending")
	writeJSON(w, 202, input)
}

// startTurn admits input id into a new turn named run.
func (d *fakeDaemon) startTurn(current *fakeSession, id, run string) {
	input := testwire.Input(current.id, id, "acp_prompt", "committed")
	input["turn"] = map[string]any{"id": run, "state": "running", "started_at": "2026-10-03T00:00:00Z", "ended_at": nil, "outcome": nil}
	d.publish(current, map[string]any{"type": "input", "data": map[string]any{"input": input}})
}

// messageNotice builds the slim stream notice for a committed history entry.
func messageNotice(entry map[string]any) map[string]any {
	return map[string]any{
		"type": "message",
		"data": map[string]any{
			"entry_id":          entry["id"],
			"position":          entry["position"],
			"kind":              entry["kind"],
			"replaces_live_ids": []string{},
		},
	}
}

// finishTurn commits the prompt and the answer and completes the turn.
func (d *fakeDaemon) finishTurn(current *fakeSession, id, run, prompt, answer, state string) {
	user := d.commit(current, "user", prompt)
	reply := d.commit(current, "assistant", answer)
	d.publish(current,
		messageNotice(user),
		messageNotice(reply),
		map[string]any{"type": "turn_completed", "data": map[string]any{"run_id": run, "state": state, "input_ids": []string{id}, "input_count": 1, "truncated": false}},
	)
}

// completeTurn admits a prompt and runs its turn to completion.
func (d *fakeDaemon) completeTurn(current *fakeSession, id, prompt string, w http.ResponseWriter) {
	acceptInput(w, current, id)
	w.(http.Flusher).Flush()
	run := "run-" + id
	go func() {
		d.startTurn(current, id, run)
		d.finishTurn(current, id, run, prompt, "ok", "completed")
	}()
}

// servePages answers GET /history from the session's rows.
func (d *fakeDaemon) servePages(current *fakeSession, w http.ResponseWriter, r *http.Request) {
	d.mu.Lock()
	rows := slices.Clone(current.rows)
	d.mu.Unlock()
	if afterRaw := r.URL.Query().Get("after"); afterRaw != "" {
		after, _ := strconv.ParseInt(afterRaw, 10, 64)
		filtered := make([]map[string]any, 0, len(rows))
		for _, row := range rows {
			if pos, ok := row["position"].(int64); ok && pos > after {
				filtered = append(filtered, row)
			}
		}
		rows = filtered
	}
	start := 0
	if next := r.URL.Query().Get("next"); next != "" {
		start, _ = strconv.Atoi(next)
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 {
		limit = len(rows)
	}
	end := min(len(rows), start+limit)
	writeJSON(w, 200, historyPage(rows[start:end], end, len(rows)))
}

// historyPage is one page of rows; newer continues at index next when rows
// remain after it.
func historyPage(rows []map[string]any, next, total int) map[string]any {
	page := map[string]any{"items": rows, "older": nil, "newer": nil, "high_water": 0}
	if len(rows) > 0 {
		page["high_water"] = rows[len(rows)-1]["position"]
	}
	if next < total {
		page["newer"] = strconv.Itoa(next)
	}
	return page
}

func (d *fakeDaemon) listSessions(w http.ResponseWriter, _ *http.Request) {
	d.mu.Lock()
	defer d.mu.Unlock()
	items := []any{}
	for _, id := range d.order {
		items = append(items, d.snapshot(d.sessions[id]))
	}
	writeJSON(w, 200, map[string]any{"items": items, "next": nil})
}

func (d *fakeDaemon) count(prefix string) int {
	d.mu.Lock()
	defer d.mu.Unlock()
	count := 0
	for _, request := range d.requests {
		if strings.HasPrefix(request, prefix) {
			count++
		}
	}
	return count
}

// fakeEditor is an ACP client speaking newline-delimited JSON-RPC to the
// real adapter (Run) over pipes.
type fakeEditor struct {
	t        *testing.T
	input    *io.PipeWriter
	arrived  chan struct{}
	done     chan error
	messages []map[string]any
	notes    []string
	mu       sync.Mutex
	nextID   int
}

func startEditor(t *testing.T, connect Connector) *fakeEditor {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	ctx, cancel := context.WithCancel(context.Background())
	e := &fakeEditor{t: t, input: inW, arrived: make(chan struct{}, 1), done: make(chan error, 1)}
	go func() {
		e.done <- Run(ctx, inR, outW, e, "test", connect)
		_ = outW.Close()
	}()
	go func() {
		scanner := bufio.NewScanner(outR)
		scanner.Buffer(make([]byte, 1<<20), 1<<26)
		for scanner.Scan() {
			var message map[string]any
			if err := json.Unmarshal(scanner.Bytes(), &message); err != nil {
				t.Errorf("unreadable adapter output %q: %v", scanner.Bytes(), err)
				continue
			}
			e.mu.Lock()
			e.messages = append(e.messages, message)
			e.mu.Unlock()
			select {
			case e.arrived <- struct{}{}:
			default:
			}
		}
		if err := scanner.Err(); err != nil {
			t.Errorf("reading adapter output: %v", err)
		}
	}()
	t.Cleanup(func() {
		_ = inW.Close()
		select {
		case err := <-e.done:
			if err != nil {
				t.Errorf("adapter exited with error: %v", err)
			}
		case <-time.After(30 * time.Second):
			t.Error("adapter did not stop after stdin closed")
		}
		cancel()
	})
	return e
}

func (e *fakeEditor) write(message map[string]any) {
	message["jsonrpc"] = "2.0"
	encoded, err := json.Marshal(message)
	if err != nil {
		e.t.Fatalf("marshal message for adapter: %v", err)
	}
	if _, err := e.input.Write(append(encoded, '\n')); err != nil {
		e.t.Fatalf("write to adapter: %v", err)
	}
}

// send writes a request and returns its id.
func (e *fakeEditor) send(method string, params any) float64 {
	e.mu.Lock()
	e.nextID++
	id := e.nextID
	e.mu.Unlock()
	e.write(map[string]any{"id": id, "method": method, "params": params})
	return float64(id)
}

func (e *fakeEditor) notify(method string, params any) {
	e.write(map[string]any{"method": method, "params": params})
}

// waitFor returns the first message that satisfies match, waiting for it.
func (e *fakeEditor) waitFor(what string, match func(map[string]any) bool) map[string]any {
	e.t.Helper()
	var found map[string]any
	e.waitUntil(what, func() bool {
		e.mu.Lock()
		messages := slices.Clone(e.messages)
		e.mu.Unlock()
		for _, message := range messages {
			if match(message) {
				found = message
				return true
			}
		}
		return false
	})
	return found
}

// waitUntil waits for condition, checking again as adapter output arrives.
func (e *fakeEditor) waitUntil(what string, condition func() bool) {
	e.t.Helper()
	if !e.within(10*time.Second, condition) {
		e.t.Fatalf("no %s from the adapter", what)
	}
}

// within reports whether condition held before timeout.
func (e *fakeEditor) within(timeout time.Duration, condition func() bool) bool {
	deadline := time.After(timeout)
	for !condition() {
		select {
		case <-e.arrived:
		case <-time.After(20 * time.Millisecond):
		case <-deadline:
			return false
		}
	}
	return true
}

func (e *fakeEditor) response(id float64) map[string]any {
	e.t.Helper()
	return e.waitFor(fmt.Sprintf("response %v", id), func(message map[string]any) bool {
		return message["id"] == id && message["method"] == nil
	})
}

func (e *fakeEditor) request(method string, params any) map[string]any {
	e.t.Helper()
	return e.response(e.send(method, params))
}

// result fails the test unless response succeeded, and returns its result.
func (e *fakeEditor) result(response map[string]any) map[string]any {
	e.t.Helper()
	if response["error"] != nil {
		e.t.Fatalf("request failed: %v", response["error"])
	}
	result, _ := response["result"].(map[string]any)
	return result
}

// refusal fails the test unless response is the JSON-RPC error code with
// reason, and returns the error.
func (e *fakeEditor) refusal(response map[string]any, code float64, reason string) map[string]any {
	e.t.Helper()
	failure, _ := response["error"].(map[string]any)
	if failure == nil {
		e.t.Fatalf("expected error %v %s, got %v", code, reason, response)
	}
	data, _ := failure["data"].(map[string]any)
	if failure["code"] != code || data["reason"] != reason {
		e.t.Fatalf("expected error %v %s, got %v", code, reason, failure)
	}
	return failure
}

func (e *fakeEditor) initialize() {
	e.t.Helper()
	e.result(e.request("initialize", map[string]any{"protocolVersion": 1, "clientCapabilities": map[string]any{}}))
}

func attachParams(session string) map[string]any {
	return map[string]any{"sessionId": session, "cwd": workspace, "mcpServers": []any{}}
}

func (e *fakeEditor) newSession() string {
	e.t.Helper()
	result := e.result(e.request("session/new", map[string]any{"cwd": workspace, "mcpServers": []any{}}))
	return result["sessionId"].(string)
}

func (e *fakeEditor) prompt(session, text string) float64 {
	return e.send("session/prompt", map[string]any{"sessionId": session, "prompt": []any{map[string]any{"type": "text", "text": text}}})
}

func (e *fakeEditor) stopReason(response map[string]any) string {
	e.t.Helper()
	reason, _ := e.result(response)["stopReason"].(string)
	return reason
}

// updates are the session/update payloads for session, in order.
func (e *fakeEditor) updates(session string) []map[string]any {
	e.mu.Lock()
	defer e.mu.Unlock()
	var updates []map[string]any
	for _, message := range e.messages {
		params, _ := message["params"].(map[string]any)
		if message["method"] == "session/update" && params["sessionId"] == session {
			updates = append(updates, params["update"].(map[string]any))
		}
	}
	return updates
}

// chunks joins the text of one kind of chunk update.
func (e *fakeEditor) chunks(session, kind string) string {
	var text strings.Builder
	for _, update := range e.updates(session) {
		if update["sessionUpdate"] == kind {
			content, _ := update["content"].(map[string]any)
			fmt.Fprint(&text, content["text"])
		}
	}
	return text.String()
}

// Write receives the adapter's diagnostics: shown with the test's output and
// kept for noted.
func (e *fakeEditor) Write(data []byte) (int, error) {
	line := strings.TrimSpace(string(data))
	e.t.Log(line)
	e.mu.Lock()
	e.notes = append(e.notes, line)
	e.mu.Unlock()
	return len(data), nil
}

// noted waits for a diagnostic containing text.
func (e *fakeEditor) noted(text string) {
	e.t.Helper()
	e.waitUntil("diagnostic "+text, func() bool {
		e.mu.Lock()
		defer e.mu.Unlock()
		return slices.ContainsFunc(e.notes, func(note string) bool { return strings.Contains(note, text) })
	})
}
