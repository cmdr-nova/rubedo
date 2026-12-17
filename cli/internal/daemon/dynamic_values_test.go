// Dynamic choices and tool arguments must preserve integers beyond float precision.
// A controlled peer advertises exact numeric values across these client surfaces.
package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

func TestDynamicIntegerChoicesAndToolArgumentsRemainExact(t *testing.T) {
	var field FormField
	if err := json.Unmarshal([]byte(`{"name":"version","label":"Version","type":"choice","required":true,"default":9007199254740993,"choices":[{"label":"Lower","value":9007199254740992},{"label":"Upper","value":9007199254740993}]}`), &field); err != nil {
		t.Fatal(err)
	}
	if selected := FormChoiceDefault(field); selected != 1 {
		t.Fatalf("adjacent integer defaults collapsed into choice %d", selected)
	}
	if err := validateFormValue(field, json.RawMessage(`9007199254740994`)); err == nil {
		t.Fatal("an undeclared adjacent integer choice was accepted")
	}
	conn := controlledEventsConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/sessions/test/history" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprint(w, `{"items":[{"id":"1","kind":"tool","phase":null,"position":1,"created_at":null,"input_id":null,"turn_id":null,"checkpoint_id":null,"content_complete":true,"content":[{"kind":"json","field":"arguments","value":{"version":9007199254740993}},{"kind":"json","field":"result","value":"ok"}],"tool":{"name":"python","tool_call_id":"call-1","progress_call_id":"progress-1","status":"completed"}}],"older":null,"newer":null,"high_water":1}`)
			return
		}
		http.NotFound(w, r)
	}, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Initial("chat")
		stream.RawBatch(fmt.Appendf(nil, `{"generation":%q,"cursor":2,"events":[{"type":"tool","sequence":2,"data":{"entry_id":"1","position":1,"tool_call_id":"call-1","progress_call_id":"progress-1","status":"completed"}}]}`, generationA))
	})
	var version any
	if err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventTool {
			version = event.ToolArgs["version"]
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if version != json.Number("9007199254740993") {
		t.Fatalf("tool argument integer changed: %#v", version)
	}
}
