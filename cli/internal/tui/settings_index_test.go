package tui

import (
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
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

func TestDiscordManagerReturnsToDeclaredFields(t *testing.T) {
	m := Workspace{State: AppStateChat, ActiveSession: &daemon.Session{ID: "session"}, Width: 100, Height: 24}
	m.Receive(openSettingsMsg{})
	fields := daemon.ExtensionSettings{Sections: []daemon.ExtensionSettingsSection{
		{Name: "discord", Label: "Discord", Fields: []daemon.ExtensionSetting{
			{Key: "debounceMs", Label: "message debounce (ms)", Kind: daemon.SettingInteger},
		}},
	}}
	m.Settings.panes = extensionPanes([]daemon.GlobalExtension{{ID: "discord", Enabled: true}}, fields.Sections, daemon.SignIns{}, true)
	m.Receive(extensionsSettings)
	m.ExtensionPicker.setExtensions([]ExtensionItem{{Name: "discord", Shelf: "channels", Enabled: true}})
	m.ExtensionPicker.Loading = false
	key := tea.KeyPressMsg{Code: 'w', Mod: tea.ModCtrl}
	_, shortcut := m.ExtensionPicker.Update(key)
	if shortcut == nil {
		t.Fatal("manage extensions has no settings action for Discord")
	}
	m.Receive(shortcut())
	if m.State != AppStateConfigPage {
		t.Fatal("Discord opened its manager before showing its fields")
	}
	m.ConfigPage, _ = m.ConfigPage.Update(configLoadedMsg{Gen: m.ConfigPage.Generation, Settings: fields})
	var cmd tea.Cmd
	m.ConfigPage, cmd = m.ConfigPage.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("missing Discord management action")
	}
	m.Receive(cmd())
	if m.State != AppStateDiscordPage {
		t.Fatal("the management action did not open Discord")
	}
	m.Receive(DiscordPageDoneMsg{})
	m.ConfigPage, _ = m.ConfigPage.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	field, ok := m.ConfigPage.current()
	if m.State != AppStateConfigPage || !ok || field.setting.Key != "debounceMs" {
		t.Fatal("leaving Discord did not return to its declared fields")
	}
}
