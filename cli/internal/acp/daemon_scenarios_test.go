// These tests run the adapter against fakeDaemon over its real HTTP client.
// They replaced end-to-end cases of e2e/acp_test.py whose daemon side is
// generic (session creation, listing, paging) or whose failure a live daemon
// cannot schedule on cue; the daemon's own rules are checked in its tests.
package acp

import (
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/property"
	"albedo/cli/internal/testwire"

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
	session := e.newSession(workspace)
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
	e.result(e.request("session/resume", attachParams(session, workspace)))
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
	session := e.newSession(workspace)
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
	e.refusal(e.request("session/load", attachParams(session, workspace)), -32603, "overlay_installed_reload_failed")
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
	e.result(e.request("session/resume", attachParams(session, workspace)))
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
	session := first.newSession(workspace)
	first.waitUntil("the session stream", func() bool { return d.subscribed(session) })
	// A daemon restart ends the stream of the idle session and its lease. A
	// prompt sent before the adapter reads that loss is admitted to the dead
	// stream and fails with it (robot-docs/acp.md), so wait for the loss.
	d.crash()
	first.noted("while idle; the next prompt reattaches")
	second := startEditor(t, connect)
	second.initialize()
	second.result(second.request("session/resume", attachParams(session, workspace)))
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
	first.result(first.request("session/load", attachParams(session, workspace)))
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
			d.publish(current, map[string]any{"type": "message", "data": map[string]any{"entry": entry}})
		}
	}
	d.history = func(current *fakeSession, w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		plan := scripts[current.id]
		mu.Unlock()
		page := 0
		start := 0
		if next := r.URL.Query().Get("next"); next != "" {
			fmt.Sscanf(next, "%d:%d", &page, &start)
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

		e.result(e.request("session/load", attachParams(id, workspace)))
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
