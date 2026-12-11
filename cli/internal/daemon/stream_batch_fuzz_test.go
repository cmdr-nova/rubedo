package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net/http"
	"testing"
)

// FuzzHandleStreamBatch fuzzes ChatClient.handleStreamBatch directly to check
// atomicity (failed batches never mutate cursor/generation/progress or deliver
// events), progress bounds, failure batch classification, and panic safety.
func FuzzHandleStreamBatch(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`[]`,
		`{}`,
		`{"generation":"` + generationA + `","cursor":1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":{"call_id":"c1","name":"run","phase":"running"}}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":null}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"session","url":"/sessions/test"}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"bad","url":"//evil"}}]}`,
		`{"generation":"` + generationA + `","cursor":99,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"history_unavailable","detail":"gone"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"","detail":"empty"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}},{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"extra"}}]}`,
		`{"generation":"short","cursor":2,"events":[]}`,
		`{"generation":"` + generationB + `","cursor":2,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":-1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":null}`,
		`{"generation":"` + generationA + `","cursor":2,"snapshot":{},"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":0,"snapshot":null,"events":[{"type":"reset","data":{"reason":"initial"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"error","sequence":2,"data":{"run_id":"r1","code":"history_publication_failed","message":"retry"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"future_unknown","sequence":2,"data":{"any":123}}]}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s), false)
		f.Add([]byte(s), true)
	}
	snapshot := canonicalSession("test", generationA, 0)
	snapshot["current_progress"] = []any{canonicalProgress("progress-a")}
	resetBatch, err := json.Marshal(map[string]any{
		"generation": generationA,
		"cursor":     1,
		"snapshot":   snapshot,
		"events": []any{
			map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}},
			canonicalText(1, "hello"),
		},
	})
	if err != nil {
		f.Fatal(err)
	}
	f.Add(resetBatch, true)
	f.Add(resetBatch, false)

	f.Fuzz(func(t *testing.T, payload []byte, fresh bool) {
		if len(payload) > 64*1024 {
			return
		}
		client := &ChatClient{agentID: "test", afterSeq: -1}
		if !fresh {
			client.afterSeq = 1
			client.afterGeneration = generationA
			client.progressCallIDs = map[string]struct{}{"existing": {}}
		}
		prevSeq := client.afterSeq
		prevGen := client.afterGeneration
		prevProgress := maps.Clone(client.progressCallIDs)

		delivered := 0
		consumed := 0
		err := client.handleStreamBatch(
			context.Background(),
			payload,
			func() { consumed++ },
			func(StreamEvent) error {
				delivered++
				return nil
			},
		)
		if err != nil {
			if _, ok := errors.AsType[*StreamError](err); !ok {
				t.Fatalf("handleStreamBatch returned non-StreamError %T: %v", err, err)
			}
			if delivered != 0 {
				t.Fatalf("failed batch delivered %d events before failing: %v", delivered, err)
			}
			if consumed != 0 {
				t.Fatalf("failed batch called onBatchConsumed %d times: %v", consumed, err)
			}
			// History publication failures intentionally call ResetStream(); all
			// other failures must preserve the prior cursor and progress state.
			var apiErr *APIError
			if !errors.As(err, &apiErr) || (apiErr.Code != "history_publication_failed" && apiErr.StatusCode != http.StatusNotFound && apiErr.StatusCode != http.StatusGone) {
				if client.afterSeq != prevSeq || client.afterGeneration != prevGen {
					t.Fatalf("failed batch mutated cursor: got (%d, %q), want (%d, %q), err=%v",
						client.afterSeq, client.afterGeneration, prevSeq, prevGen, err)
				}
				if !maps.Equal(client.progressCallIDs, prevProgress) {
					t.Fatalf("failed batch mutated progressCallIDs: got %v, want %v", client.progressCallIDs, prevProgress)
				}
			}
			return
		}

		if consumed != 1 {
			t.Fatalf("successful batch called onBatchConsumed %d times, want 1", consumed)
		}
		if !validGeneration(client.afterGeneration) {
			t.Fatalf("successful batch committed invalid generation %q", client.afterGeneration)
		}
		if client.afterSeq < 0 {
			t.Fatalf("successful batch committed negative cursor %d", client.afterSeq)
		}
		if len(client.progressCallIDs) > maxActiveToolProgress {
			t.Fatalf("successful batch exceeded maxActiveToolProgress: %d", len(client.progressCallIDs))
		}
	})
}
