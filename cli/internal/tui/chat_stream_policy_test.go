// How the chat's stream subscription reacts to each kind of stream failure:
// a protocol failure recovers durable history once and stops the second time,
// an ordinary end reconnects from the consumed cursor, and a deleted session
// stops the stream and its status polling.
package tui

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// streamPolicyChat subscribes a chat on session "test" through conn and
// returns the command waiting on its first delivery.
func streamPolicyChat(t *testing.T, conn *daemon.Connection) (ChatModel, func() any) {
	t.Helper()
	m := NewChatModel(&daemon.Session{ID: "test", Workspace: "/work"}, daemon.NewChatClient(conn, "test"))
	t.Cleanup(m.Close)
	cmd := m.startStreamSubscription()
	next := func() any {
		t.Helper()
		done := make(chan any, 1)
		go func() { done <- cmd() }()
		select {
		case msg := <-done:
			return msg
		case <-time.After(10 * time.Second):
			t.Fatal("the stream delivered nothing")
			return nil
		}
	}
	return m, next
}

func streamPolicyAttach(t *testing.T, server *httptest.Server) *daemon.Connection {
	t.Helper()
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}

func TestChatStreamRecoversOnceFromAProtocolFailureThenStops(t *testing.T) {
	// The poisoned batch is one no daemon sends (an initial batch without a
	// reset snapshot), so this fake is not checked against the contract.
	const poison = `{"generation":"` + testwire.GenerationB + `","cursor":10,"events":[{"type":"text","sequence":10,"data":{"run_id":"run-a","message_id":"message-a","text":"poison"}}]}`
	var mu sync.Mutex
	var cursors []string
	server := httptest.NewServer(testwire.Events(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		http.NotFound(w, r)
	}), func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
		after := ""
		if cmd.AfterSeq != nil {
			after = strconv.FormatInt(*cmd.AfterSeq, 10)
		}
		mu.Lock()
		cursors = append(cursors, after)
		count := len(cursors)
		mu.Unlock()
		if count == 1 || count == 3 {
			// A whole history after a reset; the stream then ends as a
			// stopping daemon's would.
			text := map[int]string{1: "first", 3: "durable"}[count]
			stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 1, "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}, testwire.Text(1, text)}, "snapshot": testwire.Session("test", testwire.GenerationA, 0)})
			return
		}
		stream.RawBatch([]byte(poison))
	}))
	t.Cleanup(server.Close)
	m, next := streamPolicyChat(t, streamPolicyAttach(t, server))

	var results []ChatStreamResultMsg
	var texts []string
	for {
		msg := next()
		if _, closed := msg.(ChatStreamClosedMsg); closed {
			break
		}
		switch msg := msg.(type) {
		case ChatStreamResultMsg:
			if results = append(results, msg); len(results) > 2 {
				t.Fatalf("the stream kept recovering: %+v", results)
			}
		case ChatStreamEventMsg:
			if msg.Event.Type == daemon.EventText {
				texts = append(texts, msg.Event.Text)
			}
		}
		// the subscription closes its channel once it gives up
		m, _ = m.Update(msg)
	}
	if len(results) != 2 || !results[0].Recovering || results[1].Recovering {
		t.Fatalf("results %+v, want one recovery then a stop", results)
	}
	if failure, ok := errors.AsType[*daemon.StreamError](results[1].Err); !ok || failure.Kind != daemon.StreamProtocol {
		t.Fatalf("stop cause %v, want a protocol failure", results[1].Err)
	}
	if !slices.Equal(texts, []string{"first", "durable"}) {
		t.Fatalf("delivered texts %q, want each whole history once and no poison", texts)
	}
	mu.Lock()
	requested := slices.Clone(cursors)
	mu.Unlock()
	// An ordinary end resumes from the consumed cursor; a recovery drops it
	// and reads the whole history again.
	if !slices.Equal(requested, []string{"", "1", "", "1"}) {
		t.Fatalf("subscriptions after %q", requested)
	}
	if !m.streamStopped || !m.Notices.HasError() {
		t.Fatal("the stopped stream left no visible failure")
	}
	if _, cmd := m.Update(ChatStatusPollMsg{SessionID: "test", Generation: m.Generation, Poll: m.statusPoll}); cmd != nil {
		t.Fatal("a stopped stream kept polling status")
	}
}

func TestChatStreamStopsForADeletedSession(t *testing.T) {
	server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		http.NotFound(w, r)
	}), func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Fail("session_deleted", "the session was deleted")
	})
	m, next := streamPolicyChat(t, streamPolicyAttach(t, server))
	result, ok := next().(ChatStreamResultMsg)
	if !ok || result.Recovering {
		t.Fatalf("a deleted session delivered %+v, want a final result", result)
	}
	failure, isStream := errors.AsType[*daemon.StreamError](result.Err)
	api, isAPI := errors.AsType[*daemon.APIError](result.Err)
	if !isStream || failure.Kind != daemon.StreamTerminal || !isAPI || api.Code != "session_deleted" {
		t.Fatalf("deleted session ended with %v", result.Err)
	}
	m, _ = m.Update(result)
	if _, cmd := m.Update(ChatStatusPollMsg{SessionID: "test", Generation: m.Generation, Poll: m.statusPoll}); cmd != nil {
		t.Fatal("a deleted session kept polling status")
	}
	if !m.Notices.HasError() {
		t.Fatal("a deleted session left no visible failure")
	}
}
