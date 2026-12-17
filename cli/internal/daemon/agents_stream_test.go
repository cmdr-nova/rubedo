// Collection streams must validate whole batches before changing the client view.
// A controlled peer supplies malformed rows and overflowing activity batches.
package daemon

import (
	"context"
	"strconv"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

func TestCollectionReadyOverflowAndAtomicValidation(t *testing.T) {
	for _, bad := range []bool{false, true} {
		t.Run(strconv.FormatBool(bad), func(t *testing.T) {
			conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
				if cmd.Type != "sessions" {
					t.Errorf("wrong collection follow type %q", cmd.Type)
				}
				stream.Initial("agents")
				if bad {
					stream.Batch(map[string]any{"events": []any{map[string]any{"type": "mail", "data": map[string]any{"mail_id": "m", "sender_session_id": nil, "sender_label": nil, "receiver_session_id": "s", "kind": "message", "external": false, "answer": false, "notifies": true, "bytes": 1}}, map[string]any{"type": "invalidate", "data": map[string]any{"urls": []any{}, "session_ids": []any{}, "scope_dirty": "false"}}}})
				} else {
					stream.Batch(map[string]any{"events": []any{map[string]any{"type": "overflow", "data": map[string]any{}}}})
				}
			})
			batches := 0
			err := StreamAgents(t.Context(), conn, func([]AgentEvent) error { batches++; return nil })
			expected := 2
			if bad {
				expected = 1
			}
			if err == nil || batches != expected {
				t.Fatalf("collection delivery changed: %v batches=%d", err, batches)
			}
		})
	}
}
