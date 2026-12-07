package daemon

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
)

// The TUI's shell commands reach the daemon only through these four routes.
// A path built without its leading slash once failed every TUI shell request
// while the daemon's own tests passed; the fake checks each exchange against
// the contract, so a route the daemon does not serve fails here.
func TestShellCommandRoutesReachTheDocumentedOperations(t *testing.T) {
	const id = "01a0fcea-2b00-7000-8000-000000000001"
	command := func(status string) map[string]any {
		var exit any
		if status != "running" {
			exit = 130
		}
		return map[string]any{"shell_command": map[string]any{
			"id": id, "command": "printf hi", "status": status, "exit_code": exit, "output": "hi\n", "output_bytes": 3,
			"model_text_bytes": 3, "truncated": false, "error": nil, "history_seq": nil, "delivery": "pending",
		}}
	}
	var mu sync.Mutex
	var seen []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Method+" "+r.URL.Path)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPut:
			_ = json.NewEncoder(w).Encode(command("running"))
		case strings.HasSuffix(r.URL.Path, "/output"):
			_, _ = w.Write([]byte(`{"text":"hi\n","next_offset":3}`))
		case strings.HasSuffix(r.URL.Path, "/stop"):
			_ = json.NewEncoder(w).Encode(command("cancelled"))
		default:
			_ = json.NewEncoder(w).Encode(command("running"))
		}
	})
	client := NewChatClient(conn, "test")
	if admitted, err := client.PutShellCommand(t.Context(), id, "printf hi"); err != nil || admitted.Status != "running" {
		t.Fatalf("put: %+v %v", admitted, err)
	}
	if read, err := client.GetShellCommand(t.Context(), id); err != nil || read.ID != id {
		t.Fatalf("get: %+v %v", read, err)
	}
	if page, err := client.GetShellCommandOutput(t.Context(), id, 0, 65536); err != nil || page.Text != "hi\n" {
		t.Fatalf("output: %+v %v", page, err)
	}
	if stopped, err := client.StopShellCommand(t.Context(), id); err != nil || stopped.Status != "cancelled" {
		t.Fatalf("stop: %+v %v", stopped, err)
	}
	base := "/sessions/test/shell-commands/" + id
	want := []string{"PUT " + base, "GET " + base, "GET " + base + "/output", "POST " + base + "/stop"}
	if !slices.Equal(seen, want) {
		t.Fatalf("requests %v, want %v", seen, want)
	}
}
