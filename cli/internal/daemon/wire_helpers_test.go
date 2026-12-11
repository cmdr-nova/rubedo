package daemon

import (
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"albedo/cli/internal/testwire"
)

const (
	generationA = testwire.GenerationA
	generationB = testwire.GenerationB
)

var (
	canonicalSession   = testwire.Session
	canonicalConfig    = testwire.Configuration
	canonicalInput     = testwire.Input
	canonicalEvent     = testwire.Event
	canonicalText      = testwire.Text
	writeBatch         = testwire.WriteBatch
	writeInitialStream = testwire.InitialStream
	canonicalProgress  = testwire.Progress
)

// controlledConnection attaches to a fake daemon whose exchanges are checked
// against docs/openapi.yaml, so its fixtures cannot drift from the contract.
func controlledConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	return attachFake(t, testwire.NewDaemon(t, serverResource(handler)))
}

// uncheckedConnection attaches to a fake that answers what no daemon sends on
// purpose: a broken batch, an unknown event or state, or an extension route the
// contract leaves to its declaration.
func uncheckedConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	server := httptest.NewServer(serverResource(handler))
	t.Cleanup(server.Close)
	return attachFake(t, server)
}

func serverResource(handler http.HandlerFunc) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		handler(w, r)
	})
}

func attachFake(t *testing.T, server *httptest.Server) *Connection {
	t.Helper()
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}
