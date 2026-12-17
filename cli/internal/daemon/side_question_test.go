package daemon

import (
	"encoding/json"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

// A malformed side_question event or snapshot field is a protocol failure:
// the client must not render an exchange it cannot trust.
func TestSideQuestionMalformedEventIsProtocolFailure(t *testing.T) {
	for _, data := range []string{
		`{"side_question":{"id":"q1","question":"why?","status":"answered","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
		`{"side_question":{"id":"q1","question":"why?","status":"mystery","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
		`{"side_question":{"id":"","question":"why?","status":"running","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
	} {
		raw := json.RawMessage(`{"type":"side_question","sequence":3,"data":` + data + `}`)
		if _, _, err := decodeChatEvent(raw); err == nil {
			t.Fatalf("malformed side question event decoded without error: %s", data)
		}
	}
}

func TestSideQuestionMalformedSnapshotIsProtocolFailure(t *testing.T) {
	snapshot := testwire.Session("test", testwire.GenerationA, 0)
	snapshot["side_question"] = map[string]any{"id": "q1", "question": "why?", "status": "answered", "answer": nil, "error": nil, "asked_at": 1, "continuation_session_id": nil, "dismissed": false}
	data, err := json.Marshal(snapshot)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := decodeSession(data); err == nil {
		t.Fatal("malformed snapshot side question decoded without error")
	}
}
