package testutil

import (
	"net"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

// AttachDaemon connects a client to a fake daemon with a default server handshake.
func AttachDaemon(t *testing.T, handler http.HandlerFunc) *daemon.Connection {
	t.Helper()
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		handler(w, r)
	}))
	addr, ok := server.Listener.Addr().(*net.TCPAddr)
	if !ok {
		t.Fatalf("expected a TCP listener for the test daemon, got %T", server.Listener.Addr())
	}
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: addr.Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}
