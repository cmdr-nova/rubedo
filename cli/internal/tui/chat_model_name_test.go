package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
)

// Catalog requests can finish after a session or provider switch. Display names
// must never retarget the request identity or label another model's chat.
func TestChatModelNameIsBoundToSessionGenerationAndProvider(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs.Names = namesPretty
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	m := NewChatModel(&daemon.Session{ID: "session", Provider: "work", Model: "model-id", Effort: "inherit"}, daemon.NewChatClient(conn, "session"))
	defer m.Close()
	reply := chatModelNameMsg{SessionID: m.SessionID, Generation: m.Generation, Profile: m.Provider, Model: m.Model, Label: "Friendly model", DefaultEffort: "medium", ProfileEffort: "high"}
	for _, stale := range []chatModelNameMsg{
		{SessionID: "other", Generation: m.Generation, Profile: m.Provider, Model: m.Model, Label: "Wrong session"},
		{SessionID: m.SessionID, Generation: m.Generation - 1, Profile: m.Provider, Model: m.Model, Label: "Old generation"},
		{SessionID: m.SessionID, Generation: m.Generation, Profile: "personal", Model: m.Model, Label: "Other provider"},
		{SessionID: m.SessionID, Generation: m.Generation, Profile: m.Provider, Model: "other-model", Label: "Other model"},
	} {
		m, _ = m.Update(stale)
		if m.displayModelName() != "model-id" {
			t.Fatalf("stale metadata changed the header: %s", m.displayModelName())
		}
	}
	m, _ = m.Update(reply)
	header := m.header(120)
	if !strings.Contains(header, "Friendly model") || !strings.Contains(header, "High") || m.Model != "model-id" {
		t.Fatal("header must use the name while requests retain the model ID")
	}
	m.Provider = "personal"
	if m.displayModelName() != "model-id" || strings.Contains(m.header(120), ":High") {
		t.Fatal("the old provider's name survived a provider switch")
	}
}
