package daemon

import (
	"encoding/json"
	"net/http"
	"testing"
)

// A single stored position may project several entries across a page boundary.
// Only the server's continuation knows which of those entries remain to read.
func TestHistoryWindowFollowsSplitPosition(t *testing.T) {
	const token = "next-part-2"
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if q.Get("limit") != "1" || q.Has("before") {
			t.Errorf("unexpected history window params: %v", q)
		}
		id := "tail"
		var older *string
		switch q.Get("next") {
		case "":
			older = new(token)
		case token:
			id = "head"
		default:
			t.Errorf("unexpected next cursor: %v", q)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{historyEntryFixture(id, "user", 1, nil, textPart(id))}, "older": older, "newer": nil, "high_water": 1})
	})
	client := NewChatClient(conn, "s")
	tokenIn := ""
	for _, id := range []string{"tail", "head"} {
		page, err := client.HistoryWindow(t.Context(), tokenIn, 1)
		if err != nil {
			t.Fatal(err)
		}
		if len(page.Events) != 1 || page.Events[0].EntryID != id || page.Before != 1 {
			t.Fatalf("unexpected page: %+v", page)
		}
		tokenIn = page.Older
	}
	if tokenIn != "" {
		t.Fatalf("history did not end: %q", tokenIn)
	}
}
