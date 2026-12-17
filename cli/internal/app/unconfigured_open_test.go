package app

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// With no provider configured, a terminal open goes to login, unless it
// asked for Daybreak Blue: that fails at once, because login cannot grant
// Blue. Neither creates a session.
func TestUnconfiguredOpenGoesToLoginOnlyForStandardAccess(t *testing.T) {
	var writes []string
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writes = append(writes, r.Method+" "+r.URL.Path)
		}
		switch r.URL.Path {
		case "/sessions":
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "next": nil})
		case "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		}
	}))
	connection := daemon.NewConnection(daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil)
	t.Cleanup(connection.HTTPClient().CloseIdleConnections)
	service := Service{Connect: func(context.Context) (*daemon.Connection, error) { return connection, nil }}
	for _, access := range []*string{nil, new(""), new("daybreak_blue")} {
		opened, err := service.PrepareOpen(t.Context(), OpenOptions{Workspace: "/work", Fresh: true, Terminal: true, CyberAccess: access})
		blue := access != nil && *access == "daybreak_blue"
		if blue && (err == nil || opened.LoginRequired || opened.Selected != nil) {
			t.Fatalf("explicit Blue entered login: %+v %v", opened, err)
		}
		if !blue && (err != nil || !opened.LoginRequired || opened.Selected != nil) {
			t.Fatalf("Standard did not go to login: %+v %v", opened, err)
		}
	}
	if len(writes) != 0 {
		t.Fatalf("an unconfigured open wrote %v", writes)
	}
}
