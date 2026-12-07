package daemon

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"testing"

	"albedo/cli/internal/daemon/protocol"
)

// summary is the least a listing may carry for one session. A generated type
// writes nulls where its lists are empty, so the lists are filled in after.
func summary(t *testing.T, id string) map[string]any {
	t.Helper()
	raw, err := json.Marshal(protocol.SessionSummary{
		ID:       id,
		RootID:   id,
		Activity: protocol.Activity{ObservedAt: "2026-01-01T00:00:00Z"},
		Status:   protocol.SessionStatus{Phase: "idle"},
	})
	if err != nil {
		t.Fatal(err)
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatal(err)
	}
	out["activity"].(map[string]any)["lines"] = []any{}
	out["current_progress"] = []any{}
	return out
}

func TestListSessionsUnderAddsThePinnedSessionsAFilterWouldDrop(t *testing.T) {
	var mu sync.Mutex
	var queries []string
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/server" {
			_, _ = writer.Write([]byte(readyServer))
			return
		}
		mu.Lock()
		queries = append(queries, request.URL.Query().Encode())
		mu.Unlock()
		items := []any{summary(t, "plain")}
		if request.URL.Query().Get("pinned") == "true" {
			items = append(items, summary(t, "pin"))
		}
		_ = json.NewEncoder(writer).Encode(map[string]any{"items": items, "next": nil})
	}))
	defer server.Close()
	snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}
	conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
	defer conn.HTTPClient().CloseIdleConnections()

	for name, test := range map[string]struct {
		query    string
		keepPins bool
		asked    []string
		listing  []string
	}{
		"nothing asked":                        {"", true, []string{"limit=200&scope=roots"}, []string{"plain"}},
		"worktrees left out":                   {"-is:worktree", true, []string{"limit=200&scope=roots&worktree=false", "limit=200&pinned=true&scope=roots"}, []string{"plain", "pin"}},
		"left out and typed":                   {"-is:worktree", false, []string{"limit=200&scope=roots&worktree=false"}, []string{"plain"}},
		"only worktrees":                       {"is:wt", true, []string{"limit=200&scope=roots&worktree=true"}, []string{"plain"}},
		"unarchived keeps pins unarchived":     {"-is:worktree -is:archived", true, []string{"archived=false&limit=200&scope=roots&worktree=false", "archived=false&limit=200&pinned=true&scope=roots"}, []string{"plain", "pin"}},
		"an archive stays exact":               {"-is:worktree is:archived", true, []string{"archived=true&limit=200&scope=roots&worktree=false"}, []string{"plain"}},
		"pinned stays asked":                   {"-is:worktree is:pinned", true, []string{"limit=200&pinned=true&scope=roots&worktree=false"}, []string{"plain", "pin"}},
		"only an unpinned list":                {"-is:pinned", true, []string{"limit=200&pinned=false&scope=roots"}, []string{"plain"}},
		"only empty":                           {"is:empty", true, []string{"empty=true&limit=200&scope=roots"}, []string{"plain"}},
		"empty left out":                       {"-is:empty", true, []string{"empty=false&limit=200&scope=roots", "limit=200&pinned=true&scope=roots"}, []string{"plain", "pin"}},
		"default exclusions keep pinned empty": {"-is:worktree -is:empty", true, []string{"empty=false&limit=200&scope=roots&worktree=false", "limit=200&pinned=true&scope=roots"}, []string{"plain", "pin"}},
		"only children":                        {"is:children", true, []string{"children=true&limit=200&scope=all"}, []string{"plain"}},
		"children left out":                    {"-is:children", true, []string{"children=false&limit=200&scope=roots"}, []string{"plain"}},
	} {
		queries = nil
		_, filter := ParseSessionQuery(test.query)
		sessions, err := ListSessionsUnder(context.Background(), conn, filter, test.keepPins)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		var ids []string
		for _, session := range sessions {
			ids = append(ids, session.ID)
		}
		if !slices.Equal(queries, test.asked) || !slices.Equal(ids, test.listing) {
			t.Errorf("%s: asked %q listed %q, want %q and %q", name, queries, ids, test.asked, test.listing)
		}
	}
}
