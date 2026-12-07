// A turn admitted at a remote host that needs a person to sign in stays
// pending with the daemon's reason. The chat probes that host and, when the
// daemon shares this machine, offers to open the daemon's ssh master here;
// the offer goes away once the turn settles.
package tui

import (
	"encoding/json"
	"net/http"
	"slices"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

func TestBlockedTurnAtARemoteHostOffersItsSignIn(t *testing.T) {
	const host, controlPath = "lockedhost", "/tmp/albedo-ssh/lockedhost"
	answer := map[string]any{
		"target": host, "state": "needs_auth", "detail": map[string]any{"code": "ssh_auth", "detail": "Permission denied (publickey)."},
		"os": nil, "architecture": nil, "home": nil, "observed_at": nil,
		"authentication": map[string]any{"control_path": controlPath, "instructions": "sign in", "ssh_target": host},
	}
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/hosts/"+host+"/probe":
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(answer)
		case r.Method == http.MethodGet && r.URL.Path == "/hosts":
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{answer}, "next": nil})
		default:
			// The receipt's own poll is not what this test is about.
			http.Error(w, "not served", http.StatusServiceUnavailable)
		}
	})
	session := &daemon.Session{ID: "s", Workspace: host + ":/srv/app"}
	model := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	t.Cleanup(model.Close)
	handle, err := daemon.NewSubmission(session.ID, daemon.SubmissionRequest{Content: new("hello behind a lock")})
	if err != nil {
		t.Fatal(err)
	}
	model.pendingUsers = []PendingUserTurn{{Handle: handle, OperationID: handle.ID(), Text: "hello behind a lock"}}
	receipt := daemon.InputReceipt{Admission: "accepted", Delivery: new("pending"), BlockingReason: &protocol.SafeReason{Code: "host_auth", Detail: "lockedhost: Permission denied (publickey)."}}

	cmd := model.handleOperationResolvedMsg(ChatOperationResolvedMsg{SessionID: session.ID, Generation: model.Generation, Handle: handle, Receipt: receipt})
	probe := hostSignInProbe(t, cmd)
	model, _ = model.Update(probe)
	auth := model.hostAuth
	if auth == nil || auth.host != host || auth.controlPath != controlPath || !auth.here {
		t.Fatalf("a turn waiting on its host's sign-in offered %+v", auth)
	}
	if !slices.ContainsFunc(model.Notices, func(n Notice) bool { return n.Message == auth.notice }) {
		t.Fatal("the sign-in offer is not shown")
	}
	if model.pendingUsers[0].BlockingReason != receipt.BlockingDetail() {
		t.Fatalf("the waiting turn lost its reason: %+v", model.pendingUsers[0])
	}

	settled := receipt
	settled.Delivery, settled.BlockingReason = new("committed"), nil
	model.handleOperationResolvedMsg(ChatOperationResolvedMsg{SessionID: session.ID, Generation: model.Generation, Handle: handle, Receipt: settled})
	if model.hostAuth != nil || slices.ContainsFunc(model.Notices, func(n Notice) bool { return n.Message == auth.notice }) {
		t.Fatal("the sign-in offer outlived the turn it was for")
	}
}

// hostSignInProbe runs every command of cmd and returns the host probe it
// answers; the receipt poll in the same batch keeps running unobserved.
func hostSignInProbe(t *testing.T, cmd tea.Cmd) chatHostAuthMsg {
	t.Helper()
	found := make(chan chatHostAuthMsg, 1)
	var run func(tea.Cmd)
	run = func(cmd tea.Cmd) {
		if cmd == nil {
			return
		}
		go func() {
			switch msg := cmd().(type) {
			case tea.BatchMsg:
				for _, child := range msg {
					run(child)
				}
			case chatHostAuthMsg:
				found <- msg
			}
		}()
	}
	run(cmd)
	select {
	case msg := <-found:
		return msg
	case <-time.After(10 * time.Second):
		t.Fatal("a turn blocked at a remote host never probed it")
		return chatHostAuthMsg{}
	}
}
