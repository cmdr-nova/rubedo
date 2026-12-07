// What the chat and the workspace do with a submission's or a creation's
// outcome: an expired receipt stops recovery but keeps the intent visible, a
// rejection gives the draft back, and navigation keeps unresolved intents.
// The daemon's admission itself is the daemon package's to test; these feed
// the outcome messages the commands would return.
package tui

import (
	"errors"
	"net/http"
	"slices"
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func intentOutcomeWorkspace(t *testing.T, sessions ...daemon.Session) *Workspace {
	t.Helper()
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: sessions}, &sessions[0], "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.setChatSession(sessions[0], false)
	return app
}

// submitIntent queues text as the chat would on enter and returns the handle
// its send would carry; the send itself is left to the caller's message.
func submitIntent(t *testing.T, m *ChatModel, text string) *daemon.OperationHandle {
	t.Helper()
	m.TextArea.SetValue(text)
	var cmds []tea.Cmd
	m.submitPrompt(text, &cmds)
	if text == "." {
		for _, pending := range m.pendingContinuations {
			return pending.Handle
		}
	}
	if len(m.pendingUsers) == 0 {
		t.Fatalf("%q was not queued", text)
	}
	return m.pendingUsers[len(m.pendingUsers)-1].Handle
}

func expiredOutcome(handle *daemon.OperationHandle) error {
	return &daemon.UncertainOutcomeError{Operation: "admit input", Handle: handle, Cause: &daemon.APIError{StatusCode: http.StatusGone, Code: "identity_expired"}}
}

func TestExpiredSubmissionsStayUnresolvedWithoutRecoveryOrCapacity(t *testing.T) {
	session, other := daemon.Session{ID: "s", Workspace: "/work"}, daemon.Session{ID: "o", Workspace: "/work"}
	app := intentOutcomeWorkspace(t, session, other)
	var handles []*daemon.OperationHandle
	for range MaxPendingUsers + 1 {
		handle := submitIntent(t, &app.Chat, "unresolved")
		var cmd tea.Cmd
		app.Chat, cmd = app.Chat.Update(ChatTurnSentMsg{SessionID: "s", Generation: app.Chat.Generation, Prompt: "unresolved", Handle: handle, OperationID: handle.ID(), Err: expiredOutcome(handle)})
		if cmd != nil {
			t.Fatal("an expired submission scheduled recovery")
		}
		handles = append(handles, handle)
	}
	if len(app.Chat.pendingUsers) != MaxPendingUsers+1 {
		t.Fatalf("expired submissions consumed the pending capacity: %d kept", len(app.Chat.pendingUsers))
	}
	for _, handle := range handles {
		if _, cmd := app.Chat.Update(ChatOperationPollMsg{SessionID: "s", Generation: app.Chat.Generation, Handle: handle}); cmd != nil {
			t.Fatal("an expired operation resumed polling")
		}
	}

	app.setChatSession(other, false)
	app.setChatSession(session, false)
	if len(app.Chat.pendingUsers) != len(handles) || slices.ContainsFunc(app.Chat.pendingUsers, func(p PendingUserTurn) bool { return !p.Expired }) {
		t.Fatalf("navigation lost an unresolved intent or its expiry: %+v", app.Chat.pendingUsers)
	}
	if _, cmd := app.Chat.Update(ChatOperationPollMsg{SessionID: "s", Generation: app.Chat.Generation, Handle: handles[0]}); cmd != nil {
		t.Fatal("navigation resumed recovery of an expired operation")
	}

	// A durable echo still reconciles an outcome whose receipt expired.
	app.Chat, _ = app.Chat.Update(ChatStreamEventMsg{SessionID: "s", Generation: app.Chat.Generation, Event: daemon.StreamEvent{Type: daemon.EventUser, OperationID: handles[0].ID(), Text: "unresolved"}})
	if slices.ContainsFunc(app.Chat.pendingUsers, func(p PendingUserTurn) bool { return p.OperationID == handles[0].ID() }) {
		t.Fatal("the durable user echo did not reconcile the expired intent")
	}
}

func TestNavigationKeepsPendingTurnsAndContinuations(t *testing.T) {
	session, other := daemon.Session{ID: "s", Workspace: "/work"}, daemon.Session{ID: "o", Workspace: "/work"}
	app := intentOutcomeWorkspace(t, session, other)
	pending := submitIntent(t, &app.Chat, "waiting after navigation")
	continuation := submitIntent(t, &app.Chat, ".")
	app.setChatSession(other, false)
	if len(app.Chat.pendingUsers) != 0 || len(app.Chat.pendingContinuations) != 0 {
		t.Fatal("another session's chat inherited pending intents")
	}
	app.setChatSession(session, false)
	if !slices.ContainsFunc(app.Chat.pendingUsers, func(p PendingUserTurn) bool { return p.OperationID == pending.ID() }) {
		t.Fatal("returning to the session lost its pending turn")
	}
	if _, ok := app.Chat.pendingContinuations[continuation.ID()]; !ok {
		t.Fatal("returning to the session lost its pending continuation")
	}
	for _, handle := range []*daemon.OperationHandle{pending, continuation} {
		if _, cmd := app.Chat.Update(ChatOperationPollMsg{SessionID: "s", Generation: app.Chat.Generation, Handle: handle}); cmd == nil {
			t.Fatalf("returning to the session stopped recovering %s", handle.ID())
		}
	}
}

func TestRejectedSubmissionRestoresPromptAndImage(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s", Workspace: "/work"})
	image := daemon.ImageAttachment{Data: "AA==", MimeType: daemon.ImagePNG, Width: 1, Height: 1, Bytes: 1}
	text := "restore this " + m.Images.add(pastedImage{ImageAttachment: image})
	handle := submitIntent(t, &m, text)
	sent := m.pendingUsers[0]
	if m.TextArea.Value() != "" {
		m.TextArea.Reset()
	}
	m, _ = m.Update(ChatTurnSentMsg{SessionID: "s", Generation: m.Generation, Prompt: sent.Text, Images: sent.Images, Handle: handle, OperationID: handle.ID(), Err: &daemon.APIError{StatusCode: http.StatusBadRequest, Code: "invalid_request"}})
	if m.TextArea.Value() != sent.Text || len(m.pendingUsers) != 0 {
		t.Fatalf("rejection lost the prompt or kept its intent: %q, %d pending", m.TextArea.Value(), len(m.pendingUsers))
	}
	if _, images := m.Images.resolve(m.TextArea.Value()); len(images) != 1 || images[0].ImageAttachment != image {
		t.Fatalf("rejection lost the attachment: %+v", images)
	}
}

func TestCreationExpiryStopsRecoveryWithoutSwitchingSession(t *testing.T) {
	initial, other := daemon.Session{ID: "s", Workspace: "/work"}, daemon.Session{ID: "o", Workspace: "/work"}
	app := intentOutcomeWorkspace(t, initial, other)
	handle, err := daemon.NewCreation(daemon.CreateSessionRequest{Workspace: "/work"})
	if err != nil {
		t.Fatal(err)
	}
	gen := app.SessionGen
	app.handleSessionCreationPreparedMsg(sessionCreationPreparedMsg{Handle: handle, Gen: gen})
	app.setChatSession(other, false)
	uncertain := &daemon.UncertainOutcomeError{Operation: "create session", Handle: handle, Cause: errors.New("acknowledgement lost")}
	if cmd := app.handleSessionCreatedMsg(sessionCreatedMsg{Handle: handle, Err: uncertain, Gen: gen}); cmd == nil {
		t.Fatal("an uncertain creation lost its recovery")
	}
	if cmd := app.handleSessionCreatedMsg(sessionCreatedMsg{Handle: handle, Err: &daemon.APIError{StatusCode: http.StatusGone, Code: "identity_expired"}, Gen: gen}); cmd != nil {
		t.Fatal("an expired creation scheduled more recovery")
	}
	if app.ActiveSession == nil || app.ActiveSession.ID != other.ID {
		t.Fatalf("creation expiry switched the session to %+v", app.ActiveSession)
	}
	if !app.Chat.Notices.HasError() && !app.Notices.HasError() {
		t.Fatal("creation expiry left no visible notice")
	}
	if cmd := app.handleSessionCreationRecoveryMsg(sessionCreationRecoveryMsg{Handle: handle, Gen: gen}); cmd != nil {
		t.Fatal("a scheduled recovery tick restarted an expired lookup")
	}
}
