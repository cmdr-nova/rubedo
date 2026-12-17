package daemon

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

// The contract defines stopping a shell command and deleting an extension row
// without a request body. The client sent {} to both, which the daemon
// tolerated but docs/openapi.yaml does not allow.
func TestOperationsWithoutARequestBodySendNone(t *testing.T) {
	const command = "01a0fcea-2b00-7000-8000-000000000001"
	var bodies []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		body, _ := io.ReadAll(r.Body)
		bodies = append(bodies, r.Method+" "+string(body))
		if r.Method == http.MethodPost {
			_, _ = io.WriteString(w, `{"shell_command":`+strings.Replace(shellFixture, `"status":"completed"`, `"status":"running"`, 1)+`}`)
			return
		}
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(server.Close)
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	_, _ = StopShellCommand(t.Context(), conn, "s", command)
	var action PageAction
	if err := json.Unmarshal([]byte(`{"method":"DELETE","path_template":"/extensions/work/items/{id}","path":{"id":{"source":"literal","value":"8"}}}`), &action.Operation); err != nil {
		t.Fatal(err)
	}
	if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action}); err != nil {
		t.Fatal(err)
	}
	if len(bodies) != 2 || bodies[0] != "POST " || bodies[1] != "DELETE " {
		t.Fatalf("requests carried bodies: %q", bodies)
	}
}
