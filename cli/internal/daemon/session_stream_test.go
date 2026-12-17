// Malformed replay batches must leave callbacks and cursors untouched.
// A controlled peer can inject these faults and unknown events into one stream.
package daemon

import (
	"context"
	"errors"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

func TestSessionReplayRejectsWholeBatchAndRetainsCursor(t *testing.T) {
	for _, failure := range []string{"gap", "wrong cursor", "missing sequence", "malformed later event", "invalid invalidate", "changed generation", "malformed generation", "callback"} {
		t.Run(failure, func(t *testing.T) {
			var requests atomic.Int32
			callbackCause := errors.New("consumer stopped")
			conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
				if cmd.Type != "session" || cmd.SessionID != "test" {
					t.Errorf("wrong subscription %+v", cmd)
				}
				switch requests.Add(1) {
				case 1:
					stream.Initial("chat")
				case 2:
					if cmd.AfterSeq == nil || *cmd.AfterSeq != 1 || cmd.AfterGeneration != generationA {
						t.Errorf("lost resume cursor %+v", cmd)
					}
					generation := generationA
					cursor := int64(2)
					events := []any{canonicalText(2, "uncommitted")}
					switch failure {
					case "invalid invalidate":
						events = append(events, canonicalEvent("invalidate", 3, map[string]any{"kind": "unknown", "url": "/sessions/test/events"}))
						cursor = 3
					case "gap":
						events = []any{canonicalText(3, "gap")}
						cursor = 3
					case "wrong cursor":
						cursor = 3
					case "missing sequence":
						events = []any{map[string]any{"type": "text", "data": map[string]any{}}}
					case "malformed later event":
						events = append(events, canonicalEvent("status", 3, map[string]any{"phase": false, "run_id": nil, "interrupt_requested": false, "blocking_reason": nil}))
						cursor = 3
					case "changed generation":
						generation = generationB
					case "malformed generation":
						generation = "short"
					}
					stream.Batch(map[string]any{"generation": generation, "cursor": cursor, "events": events})
				case 3:
					if cmd.AfterSeq == nil || *cmd.AfterSeq != 1 {
						t.Errorf("rejected batch committed cursor %+v", cmd)
					}
					stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "events": []any{canonicalText(2, "replayed")}})
				}
			})
			client := NewChatClient(conn, "test")
			var texts []string
			callback := func(event StreamEvent) error {
				if event.Type == EventText {
					if failure == "callback" && event.Text == "uncommitted" {
						return callbackCause
					}
					texts = append(texts, event.Text)
				}
				return nil
			}
			if err := client.Stream(t.Context(), 0, callback); err != nil {
				t.Fatal(err)
			}
			err := client.Stream(t.Context(), 0, callback)
			if err == nil {
				t.Fatal("invalid batch delivered")
			}
			if failure == "callback" && !errors.Is(err, callbackCause) {
				t.Fatalf("callback cause lost %v", err)
			}
			if err = client.Stream(t.Context(), 0, callback); err != nil {
				t.Fatal(err)
			}
			if strings.Join(texts, ",") != "hello,replayed" {
				t.Fatalf("partial invalid batch reached client: %v", texts)
			}
		})
	}
}

func TestSessionUnknownEventsAdvanceCursorAndCancellationClearsIt(t *testing.T) {
	var requests atomic.Int32
	conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
		switch requests.Add(1) {
		case 1:
			stream.Initial("chat")
			stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "events": []any{canonicalEvent("future", 2, map[string]any{})}})
		case 2:
			if cmd.AfterSeq == nil || *cmd.AfterSeq != 2 {
				t.Errorf("unknown event cursor lost: %+v", cmd)
			}
			stream.Batch(map[string]any{"generation": generationA, "cursor": 3, "events": []any{canonicalText(3, "cancel")}})
		case 3:
			if cmd.AfterSeq != nil {
				t.Errorf("cancelled lifetime resumed: %+v", cmd)
			}
			stream.Initial("chat")
		}
	})
	client := NewChatClient(conn, "test")
	if err := client.Stream(t.Context(), 0, func(StreamEvent) error { return nil }); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	_ = client.Stream(ctx, 0, func(StreamEvent) error { cancel(); return context.Canceled })
	if err := client.Stream(t.Context(), 0, func(StreamEvent) error { return nil }); err != nil {
		t.Fatal(err)
	}
}

func TestSessionResetPrecedesLiveUpdates(t *testing.T) {
	status := func(detail string) map[string]any {
		return map[string]any{
			"phase": "idle", "run_id": nil, "interrupt_requested": false,
			"blocking_reason": map[string]any{"code": "inputs_blocked", "detail": detail},
		}
	}
	snapshot := canonicalSession("test", generationA, 0)
	snapshot["status"] = status("provider disabled")
	snapshot["current_progress"] = []any{canonicalProgress("progress-a")}
	conn := uncheckedEventsConnection(t, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "snapshot": snapshot, "events": []any{
			map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}},
			canonicalEvent("tool_progress", 1, map[string]any{"progress": nil}),
			canonicalEvent("status", 2, status("workspace unavailable")),
		}})
	})
	var progress []bool
	var blockers []string
	var reason ResetReason
	err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventReset {
			reason = event.Reset
			if event.Snapshot != nil {
				blockers = append(blockers, event.Snapshot.Status.BlockingReason)
			}
		}
		if event.Type == EventToolProgress {
			progress = append(progress, event.Progress != nil)
		}
		if event.Type == "status" && event.Status != nil {
			blockers = append(blockers, event.Status.BlockingReason)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(progress, []bool{true, false}) {
		t.Fatalf("reset restored stale progress: %v", progress)
	}
	if !slices.Equal(blockers, []string{"provider disabled", "workspace unavailable"}) {
		t.Fatalf("block reasons out of order or lost: %q", blockers)
	}
	// the chat keeps its notices across a subscription's first reset
	if reason != "initial" {
		t.Fatalf("reset reason %q, want initial", reason)
	}
}

func TestProgressOverflowIsRejectedBeforeCallbacks(t *testing.T) {
	conn := uncheckedEventsConnection(t, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		events := []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}
		for i := range 33 {
			events = append(events, canonicalEvent("tool_progress", int64(i+1), map[string]any{"progress": canonicalProgress(strconv.Itoa(i))}))
		}
		events = append(events, canonicalEvent("tool_progress", 34, map[string]any{"progress": nil}))
		stream.Batch(map[string]any{"generation": generationA, "cursor": 34, "snapshot": canonicalSession("test", generationA, 0), "events": events})
	})
	calls := 0
	err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(StreamEvent) error { calls++; return nil })
	if err == nil || calls != 0 {
		t.Fatalf("intermediate overflow delivered: %v calls=%d", err, calls)
	}
}

// The daemon that restarts under a client is often an older build than the
// client, and older daemons end a stream with a daemon_unavailable failure
// batch while they shut down. The e2e suites run one build on both sides, so
// only this test sends that batch.
func TestFailureBatchFromStoppingDaemonIsTransient(t *testing.T) {
	for code, want := range map[string]StreamFailureKind{
		"daemon_unavailable":  StreamTransient,
		"daemon_stopping":     StreamTransient,
		"history_unavailable": StreamTerminal,
	} {
		client := NewChatClient(NewConnection(ConnectionSnapshot{Port: 1}, nil), "s")
		wire := `{"generation":"abcdefghijklmnopqrstuv","cursor":3,"events":[{"type":"failure","data":{"code":"` + code + `","detail":"gone"}}]}`
		err := client.handleStreamBatch(context.Background(), []byte(wire), nil, func(StreamEvent) error { return nil })
		var failure *StreamError
		if !errors.As(err, &failure) || failure.Kind != want {
			t.Errorf("%s failure batch: %v, want kind %d", code, err, want)
		}
	}
}
