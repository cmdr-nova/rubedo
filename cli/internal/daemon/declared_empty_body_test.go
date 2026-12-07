package daemon

import (
	"encoding/json"
	"io"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon/protocol"
)

// A declared mutation with no body bindings still sends the empty object its
// operation requires: /retitle reached the daemon with no body and was
// refused. The fake checks the request against the contract.
func TestDeclaredMutationWithoutBindingsSendsAnEmptyObject(t *testing.T) {
	var body []byte
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"message":"Generating a session name."}`)
	})
	action := PageAction{Operation: protocol.ActionOperation{Method: http.MethodPost, PathTemplate: "/sessions/owner/title-generation", ResultSchema: json.RawMessage(`{}`)}}
	if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action, Session: &Session{ID: "owner"}}); err != nil {
		t.Fatal(err)
	}
	if string(body) != "{}" {
		t.Fatalf("sent body %q", body)
	}
}
