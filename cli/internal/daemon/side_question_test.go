package daemon

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"albedo/cli/internal/testwire"
)

// A malformed side_question event or snapshot field is a protocol failure:
// the client must not render an exchange it cannot trust.
func TestSideQuestionMalformedEventIsProtocolFailure(t *testing.T) {
	for _, data := range []string{
		`{"side_question":{"id":"q1","question":"why?","status":"answered","answer":null,"error":null,"asked_at":1,"continuation_session_id":null}}`,
		`{"side_question":{"id":"q1","question":"why?","status":"mystery","answer":null,"error":null,"asked_at":1,"continuation_session_id":null}}`,
		`{"side_question":{"id":"","question":"why?","status":"running","answer":null,"error":null,"asked_at":1,"continuation_session_id":null}}`,
	} {
		raw := json.RawMessage(`{"type":"side_question","sequence":3,"data":` + data + `}`)
		if _, err := decodeChatEvent(raw); err == nil {
			t.Fatalf("malformed side question event decoded without error: %s", data)
		}
	}
}

func TestSideQuestionEventWireShape(t *testing.T) {
	raw := json.RawMessage(`{"type":"side_question","sequence":3,"data":{"side_question":{"id":"01a0fcea-2b00-7000-8000-000000000001","question":"which file owns retries?","status":"answered","answer":"retry.go","error":null,"asked_at":1794268800000,"continuation_session_id":null}}}`)
	got, err := decodeChatEvent(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.Type != EventSideQuestion || got.SideQuestion == nil || got.SideQuestion.Status != "answered" || got.SideQuestion.Answer == nil || *got.SideQuestion.Answer != "retry.go" {
		t.Fatalf("decoded side question event: %#v", got)
	}
}

func TestSideQuestionAskAndCancelRoundTrip(t *testing.T) {
	var paths []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		paths = append(paths, r.Method+" "+r.URL.Path)
		status := "running"
		if r.Method == http.MethodPost {
			status = "cancelled"
		} else {
			body, _ := io.ReadAll(r.Body)
			if string(body) != `{"question":"which file?"}` {
				t.Errorf("ask body = %s", body)
			}
		}
		_, _ = io.WriteString(w, `{"side_question":{"id":"q1","question":"which file?","status":"`+status+`","answer":null,"error":null,"asked_at":1,"continuation_session_id":null}}`)
	}))
	t.Cleanup(server.Close)
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	client := NewChatClient(conn, "session-a")
	if !client.SideQuestionsSupported() {
		t.Fatal("attached daemon did not report side_questions")
	}
	asked, err := client.AskSideQuestion(t.Context(), "q1", "which file?")
	if err != nil || asked.Status != "running" {
		t.Fatalf("ask = %#v, err = %v", asked, err)
	}
	cancelled, err := client.CancelSideQuestion(t.Context(), "q1")
	if err != nil || cancelled.Status != "cancelled" {
		t.Fatalf("cancel = %#v, err = %v", cancelled, err)
	}
	want := []string{"PUT /sessions/session-a/side-questions/q1", "POST /sessions/session-a/side-questions/q1/cancel"}
	if len(paths) != 2 || paths[0] != want[0] || paths[1] != want[1] {
		t.Fatalf("paths = %v, want %v", paths, want)
	}
}

func TestSideQuestionMalformedSnapshotIsProtocolFailure(t *testing.T) {
	snapshot := testwire.Session("test", testwire.GenerationA, 0)
	snapshot["side_question"] = map[string]any{"id": "q1", "question": "why?", "status": "answered", "answer": nil, "error": nil, "asked_at": 1, "continuation_session_id": nil}
	data, err := json.Marshal(snapshot)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := decodeSession(data); err == nil {
		t.Fatal("malformed snapshot side question decoded without error")
	}
	snapshot["side_question"] = map[string]any{"id": "q1", "question": "why?", "status": "answered", "answer": "because", "error": nil, "asked_at": 1, "continuation_session_id": nil}
	data, err = json.Marshal(snapshot)
	if err != nil {
		t.Fatal(err)
	}
	session, err := decodeSession(data)
	if err != nil {
		t.Fatal(err)
	}
	if session.SideQuestion == nil || session.SideQuestion.Answer == nil || *session.SideQuestion.Answer != "because" {
		t.Fatalf("snapshot side question: %#v", session.SideQuestion)
	}
}
