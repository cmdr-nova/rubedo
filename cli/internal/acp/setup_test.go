package acp

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/testwire"
)

type setupBackend struct {
	Backend

	conn    *daemon.Connection
	entered chan struct{}
	unblock chan struct{}
	calls   chan string
}

func (b *setupBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{Models: []string{"fixture/model"}, Efforts: map[string][]string{}, Windows: map[string][]int{}}, nil
}

func (b *setupBackend) Refresh(_ context.Context, _ string, settings app.ACPSettings) (app.ACPSettings, error) {
	settings.Model = "fixture/model"
	settings.Effort = app.EffortInherit
	return settings, nil
}

func (b *setupBackend) Observer(id string, cursor protocol.Cursor) *daemon.ChatClient {
	client := daemon.NewChatClient(b.conn, id)
	client.SeedCursor(cursor)
	return client
}

func (b *setupBackend) Resume(_ context.Context, id, cwd string, _ []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	b.calls <- cwd
	cutoff := int64(0)
	if cwd == "/blocked" {
		cutoff = 1
	}
	return protocol.ACPAttachment{SessionID: id, Cursor: protocol.Cursor{Generation: testwire.GenerationA}, HistoryCutoff: cutoff}, nil
}

func (b *setupBackend) New(ctx context.Context, cwd string, servers []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	return b.Resume(ctx, "00000000-0000-0000-0000-000000000002", cwd, servers)
}

func (b *setupBackend) Release(context.Context, string) error {
	panic("replacement released the daemon lease")
}

func (b *setupBackend) List(context.Context, *string, *string) (protocol.SessionPage, error) {
	return protocol.SessionPage{}, nil
}

func (b *setupBackend) History(ctx context.Context, _ string, _ daemon.ACPHistoryCursor, _ int64) ([]daemon.StreamEvent, daemon.ACPHistoryCursor, error) {
	close(b.entered)
	select {
	case <-b.unblock:
		return nil, daemon.ACPHistoryCursor{Position: 1, Done: true}, nil
	case <-ctx.Done():
		return nil, daemon.ACPHistoryCursor{}, ctx.Err()
	}
}

func TestBlockedLoadAllowsOtherSessionsAndOrdersReplacement(t *testing.T) {
	s, wire := testSession(t)
	server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/acp-plan") {
			// What the daemon answers for a session it holds no ACP marker for.
			testwire.WriteProblem(w, http.StatusConflict, "not_acp_session", "this session was not created over ACP")
			return
		}
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", "no such session")
	}), func(ctx context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		// The daemon accepts a follow from the attachment's cursor with an
		// empty catch-up batch; the attachment stands in for the reset.
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 0, "events": []any{}})
		<-ctx.Done()
	})
	t.Cleanup(server.Close)
	b := &setupBackend{conn: daemon.NewConnection(daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil), entered: make(chan struct{}), unblock: make(chan struct{}), calls: make(chan string, 8)}
	a := s.adapter
	a.backend = b
	a.sessions = map[string]*session{}
	t.Cleanup(func() {
		a.cancel()
		a.mu.Lock()
		for _, current := range a.sessions {
			current.stop()
		}
		a.mu.Unlock()
	})
	t.Cleanup(a.cancel)
	requestFor := func(name method, id, cwd string) request {
		params, err := json.Marshal(map[string]any{"sessionId": id, "cwd": cwd, "mcpServers": []any{}})
		if err != nil {
			t.Fatal(err)
		}
		return request{Method: name, ID: json.RawMessage("1"), Params: params}
	}
	id := "00000000-0000-0000-0000-000000000001"
	loadDone := make(chan struct{})
	go func() { a.reserve(requestFor(methodLoad, id, "/blocked"), (*adapter).setup)(); close(loadDone) }()
	select {
	case <-b.entered:
	case <-time.After(30 * time.Second):
		t.Fatal("history not reached")
	}
	first := a.reserve(requestFor(methodResume, id, "/first"), (*adapter).setup)
	second := a.reserve(requestFor(methodResume, id, "/second"), (*adapter).setup)
	done := make(chan struct{})
	go func() { second(); close(done) }()
	go first()
	otherDone := make(chan struct{})
	go func() {
		a.list(request{ID: json.RawMessage("2"), Params: json.RawMessage("{}")})
		a.reserve(requestFor(methodNew, "", "/new"), (*adapter).setup)()
		a.reserve(requestFor(methodResume, "00000000-0000-0000-0000-000000000003", "/other"), (*adapter).setup)()
		close(otherDone)
	}()
	select {
	case <-otherDone:
	case <-time.After(30 * time.Second):
		t.Fatal("blocked load stalled another session")
	}
	close(b.unblock)
	select {
	case <-loadDone:
	case <-time.After(30 * time.Second):
		t.Fatal("load did not finish")
	}
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("replacement did not finish")
	}
	var calls []string
	for len(b.calls) > 0 {
		calls = append(calls, <-b.calls)
	}
	if len(calls) != 5 || calls[0] != "/blocked" || calls[3] != "/first" || calls[4] != "/second" {
		t.Fatalf("attachment order %v", calls)
	}
	a.mu.Lock()
	current := a.sessions[id]
	a.mu.Unlock()
	if current == nil || current.ctx.Err() != nil {
		t.Fatal("stale replacement installed")
	}
	<-a.writer.flush()
	responses := 0
	for len(wire.written) > 0 {
		var message map[string]any
		if err := json.Unmarshal(<-wire.written, &message); err != nil {
			t.Fatal(err)
		}
		if _, ok := message["id"]; ok {
			responses++
		}
	}
	if responses != 6 {
		t.Fatalf("responses: %d", responses)
	}
}

type refusedResumeBackend struct {
	Backend

	prior *session
}

func (b refusedResumeBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{}, nil
}

func (b refusedResumeBackend) Resume(context.Context, string, string, []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	b.prior.mu.Lock()
	defer b.prior.mu.Unlock()
	//nolint:contextcheck // simulates a live stream event on the prior session's own context, independent of the resume RPC ctx
	if err := b.prior.consumeLocked(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "live", Text: "during validation"}); err != nil {
		return protocol.ACPAttachment{}, err
	}
	return protocol.ACPAttachment{}, &daemon.APIError{StatusCode: 409, Code: "workspace_mismatch"}
}

func (b refusedResumeBackend) Release(context.Context, string) error {
	panic("a rejected replacement released its lease")
}

func TestPauseAndResumeKeepUncertainObservation(t *testing.T) {
	s, _ := testSession(t)
	s.mu.Lock()
	s.observation = lost
	s.buffered = []daemon.StreamEvent{{Type: daemon.EventText, Text: "old"}}
	s.mu.Unlock()
	s.pauseObservation()
	s.mu.Lock()
	paused := s.observation
	s.mu.Unlock()
	if paused != lost {
		t.Fatalf("pause erased uncertain observation: %v", paused)
	}
	s.resumeObservation()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost || len(s.buffered) != 1 {
		t.Fatalf("resume drained an uncertain observer: %+v", s)
	}
}

func TestParseSetupAcceptsNullMCPServers(t *testing.T) {
	for _, name := range []method{methodNew, methodLoad, methodResume} {
		params := json.RawMessage(`{"cwd":"/tmp","sessionId":"00000000-0000-0000-0000-000000000001","mcpServers":null}`)
		if _, refusal := parseSetup(request{Method: name, Params: params}); refusal != nil {
			t.Fatalf("%s rejected null mcpServers: %v", name, refusal)
		}
		// A relative cwd is refused before any session exists.
		for _, cwd := range []string{"relative/project", "", "./x", "~/x"} {
			params := json.RawMessage(`{"cwd":"` + cwd + `","mcpServers":[]}`)
			if _, refusal := parseSetup(request{Method: name, Params: params}); refusal == nil || refusal.Code != -32602 {
				t.Fatalf("%s accepted cwd %q: %v", name, cwd, refusal)
			}
		}
	}
}

func TestRejectedReplacementKeepsObserverAndBufferedOutput(t *testing.T) {
	s, wire := testSession(t)
	s.id = "00000000-0000-0000-0000-000000000001"
	s.turn = "turn"
	s.adapter.sessions = map[string]*session{s.id: s}
	s.adapter.backend = refusedResumeBackend{prior: s}
	s.adapter.setup(request{Method: methodResume, ID: json.RawMessage("1"), Params: json.RawMessage(`{"sessionId":"00000000-0000-0000-0000-000000000001","cwd":"/wrong","mcpServers":[]}`)})
	<-s.adapter.writer.flush()
	if s.adapter.sessions[s.id] != s || s.ctx.Err() != nil || s.observation == lost || s.observation == buffering || s.live["live"] == nil || s.live["live"].bytes != len("during validation") {
		t.Fatal("rejected replacement changed the existing observer")
	}
	if len(wire.written) != 2 {
		t.Fatalf("expected buffered update and refusal, got %d messages", len(wire.written))
	}
}
