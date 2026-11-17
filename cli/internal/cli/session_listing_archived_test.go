package cli

import (
	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testwire"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestListedIDDistinguishesArchivedRoot(t *testing.T) {
	ids := []string{"019c1234-5678-7000-8000-000000000001", "019c1234-5680-7000-8000-000000000002"}
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/sessions" {
			t.Errorf("unexpected request %s", r.URL)
			http.NotFound(w, r)
			return
		}
		var items []any
		for i, id := range ids {
			row := testwire.Session(id, testwire.GenerationA, 0)
			row["preferences"].(map[string]any)["archived"] = i == 1
			items = append(items, row)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "next": nil})
	}))
	defer peer.Close()
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: peer.Listener.Addr().(*net.TCPAddr).Port}, nil)
	deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return conn, nil }}}
	var out strings.Builder
	if err := Execute(t.Context(), []string{"sessions"}, deps, Streams{Out: &out, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	rows := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(rows) != 2 {
		t.Fatal(rows)
	}
	printed := strings.Fields(rows[1])[0]
	if !strings.HasPrefix(ids[0], printed) || strings.HasPrefix(ids[1], printed) {
		t.Fatalf("printed %q for active %s with archived %s", printed, ids[0], ids[1])
	}
}
