package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
)

// A subpage opened by the extensions picker used to send Esc straight to chat.
func TestSettingsKeepsPickerWhenReturningFromNestedDiscord(t *testing.T) {
	m := Workspace{State: AppStateChat, ActiveSession: &daemon.Session{ID: "session"}, Width: 100, Height: 24}
	m.Receive(openSettingsMsg{})
	for _, key := range typedKeys("extensions") {
		m.Settings, _ = m.Settings.Update(key)
	}
	m.Receive(extensionsSettings)
	m.Receive(ChatOpenDiscordPageMsg{})
	m.Receive(DiscordPageDoneMsg{})
	if m.State != AppStateExtensionPicker {
		t.Fatal("leaving Discord skipped the extensions picker")
	}
	m.Receive(ExtensionPickerDoneMsg{})
	if m.State != AppStateSettings || m.Settings.input.Value() != "extensions" {
		t.Fatal("leaving extensions lost the settings search")
	}
	m.Receive(closeSettingsMsg{})
	if m.State != AppStateChat {
		t.Fatal("exiting settings did not return to chat")
	}
}
