package tui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// A queued Enter must not run an unrelated command if the screen changed
// after the user picked an action in F1.
func TestShortcutSelectionAcrossRouteChange(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		app := &Workspace{State: AppStateSessionPicker, SessionPicker: NewSessionViewer("")}
		app.mount()
		client := app.Client
		client.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
		client.Update(tea.KeyPressMsg{Code: tea.KeyF1})
		for range rapid.IntRange(0, 14).Draw(t, "previous selection") {
			client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		}
		client.Update(openSettingsMsg{})
		client.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if !strings.Contains(client.View().Content, "shortcuts") {
			t.Fatal("Enter ran the command under the old cursor on a new screen")
		}
		client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		client.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if strings.Contains(client.View().Content, "shortcuts") {
			t.Fatal("could not run a newly selected command")
		}
	})
}
