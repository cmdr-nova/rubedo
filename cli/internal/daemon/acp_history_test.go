package daemon

// One durable provider row can produce multiple display entries at the same
// position. A pager that requires strictly increasing positions drops later
// entries, such as the thought or text from that row.
import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"testing"
)

func TestACPHistoryKeepsCompleteDisplayGroup(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("after") != "0" || r.URL.Query().Get("limit") != "100" {
			t.Error(r.URL)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{
			historyEntryFixture("thought", "thinking", 1, nil, textPart("same")),
			historyEntryFixture("answer", "assistant", 1, nil, textPart("same")),
			historyEntryFixture("later", "assistant", 2, nil, textPart("after capture")),
		}, "older": nil, "newer": nil, "high_water": 2})
	})
	events, next, err := ACPHistory(context.Background(), conn, "s", ACPHistoryCursor{}, 1)
	if err != nil || next.Position != 1 || !next.Done {
		t.Fatal(next, err)
	}
	var messages []string
	for _, event := range events {
		if !event.Replayed || event.Position != 1 {
			t.Fatalf("expected a positioned replay row: %+v", event)
		}
		messages = append(messages, event.EntryID+":"+event.Text)
	}
	if !slices.Equal(messages, []string{"thought:same", "answer:same"}) {
		t.Fatalf("display entries through capture: %v", messages)
	}
}
