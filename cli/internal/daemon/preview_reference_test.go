package daemon

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

// A long message reaches a session preview as a content reference. The
// session list and the agents view read it in full rather than failing the
// preview or showing the reference.
func TestSessionPreviewReadsReferencedMessagesInFull(t *testing.T) {
	long := strings.Repeat("long preview line ", 12000)
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/sessions/s":
			session := testwire.Session("s", testwire.GenerationA, 1)
			session["history"] = map[string]any{"items": []any{historyEntryFixture("a", "assistant", 1, nil, referencePart("a", "text", len(long)))}, "older": nil, "newer": nil, "high_water": 1}
			_ = json.NewEncoder(w).Encode(session)
		case "/sessions/s/history/content":
			writeBatchPage(t, w, []any{pagePart("a", "text", 0, long, true)}, nil)
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
		}
	})
	preview, err := GetSessionPreview(t.Context(), conn, "s", 16)
	if err != nil {
		t.Fatal(err)
	}
	if len(preview.Items) != 1 || preview.Items[0].Preview != long {
		t.Fatalf("preview items %d, first %d bytes; want the whole message", len(preview.Items), len(preview.Items[0].Preview))
	}
}
