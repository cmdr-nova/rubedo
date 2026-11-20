package daemon

import (
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strconv"
	"sync"
	"testing"

	"albedo/cli/internal/property"

	"pgregory.net/rapid"
)

// A session stream commits its cursor batch by batch: a batch that breaks
// any rule (sequence gap, cursor that is not its last event, an event with
// no sequence or a malformed body, a changed or malformed generation, or a
// callback that fails) is rejected whole. None of its events reach the
// client, the cursor stays at the last valid batch, and the next stream
// resumes from there. This generates runs of valid batches with one broken
// batch, or none, at the end; the eight named cases of
// TestSessionReplayRejectsWholeBatchAndRetainsCursor stay as examples.
func TestSessionStreamCommitsOnlyWholeValidBatches(t *testing.T) {
	breaks := []string{"", "gap", "wrong cursor", "missing sequence", "malformed later event", "changed generation", "malformed generation", "callback"}
	property.Check(t, func(r *rapid.T) {
		sizes := rapid.SliceOfN(rapid.IntRange(1, 3), 0, 5).Draw(r, "batches")
		broken := rapid.SampledFrom(breaks).Draw(r, "break")
		brokenSize := rapid.IntRange(1, 3).Draw(r, "broken size")

		// The model: texts the client must see and the cursor it must resume from.
		var want []string
		cursor := int64(1)
		var batches []map[string]any
		for index, size := range sizes {
			var events []any
			for n := range size {
				cursor++
				text := fmt.Sprintf("b%d-%d", index, n)
				events = append(events, canonicalText(cursor, text))
				want = append(want, text)
			}
			batches = append(batches, map[string]any{"generation": generationA, "cursor": cursor, "events": events})
		}
		committed := cursor
		failing := ""
		if broken != "" {
			generation := generationA
			next := committed
			var events []any
			for n := range brokenSize {
				next++
				text := fmt.Sprintf("broken-%d", n)
				if n == 0 {
					failing = text
				}
				events = append(events, canonicalText(next, text))
			}
			last := next
			switch broken {
			case "gap":
				events[0] = canonicalText(committed+2, failing)
				if brokenSize == 1 {
					last = committed + 2
				}
			case "wrong cursor":
				last = next + 1
			case "missing sequence":
				events[len(events)-1] = map[string]any{"type": "text", "data": map[string]any{}}
			case "malformed later event":
				next++
				events = append(events, canonicalEvent("status", next, map[string]any{"phase": false, "run_id": nil, "interrupt_requested": false, "blocking_reason": nil}))
				last = next
			case "changed generation":
				generation = generationB
			case "malformed generation":
				generation = "short"
			}
			batches = append(batches, map[string]any{"generation": generation, "cursor": last, "events": events})
		}

		var mu sync.Mutex
		var problems []string
		requests := 0
		conn := controlledConnection(t, func(w http.ResponseWriter, req *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			mu.Lock()
			requests++
			request := requests
			mu.Unlock()
			switch request {
			case 1:
				writeInitialStream(w, "chat")
				for _, batch := range batches {
					writeBatch(w, batch)
				}
			default:
				query := req.URL.Query()
				if query.Get("after_seq") != strconv.FormatInt(committed, 10) || query.Get("after_generation") != generationA {
					mu.Lock()
					problems = append(problems, fmt.Sprintf("resumed from %s, want %d", req.URL.RawQuery, committed))
					mu.Unlock()
				}
				writeBatch(w, map[string]any{"generation": generationA, "cursor": committed + 1, "events": []any{canonicalText(committed+1, "replayed")}})
			}
		})
		client := NewChatClient(conn, "test")
		stop := errors.New("consumer stopped")
		var got []string
		callback := func(event StreamEvent) error {
			if event.Type != EventText {
				return nil
			}
			if broken == "callback" && event.Text == failing {
				return stop
			}
			got = append(got, event.Text)
			return nil
		}
		err := client.Stream(t.Context(), 0, callback)
		if (err != nil) != (broken != "") {
			r.Fatalf("break %q: stream error %v", broken, err)
		}
		if broken == "callback" && !errors.Is(err, stop) {
			r.Fatalf("callback cause lost: %v", err)
		}
		if err := client.Stream(t.Context(), 0, callback); err != nil {
			r.Fatalf("resume: %v", err)
		}
		mu.Lock()
		defer mu.Unlock()
		if len(problems) > 0 {
			r.Fatal(problems)
		}
		want = append(append([]string{"hello"}, want...), "replayed")
		if !slices.Equal(got, want) {
			r.Fatalf("break %q delivered %v, want %v", broken, got, want)
		}
	})
}
