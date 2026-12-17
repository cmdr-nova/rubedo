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
	"albedo/cli/internal/testutil/testwire"
)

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
