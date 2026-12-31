package extensions

import (
	"errors"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	shiftEnter := tea.KeyPressMsg{Code: tea.KeyEnter, Mod: tea.ModShift}
	typed := func(text string) []tea.Msg {
		var keys []tea.Msg
		for _, r := range text {
			keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
		}
		return keys
	}
	tuishots.Register("extensions",
		tuishots.State{Name: "list", View: extensionsShot(nil)},
		tuishots.State{Name: "filtering", View: extensionsShot(nil, typed("codex")...)},
		tuishots.State{Name: "no-match", View: extensionsShot(nil, typed("zzz")...)},
		tuishots.State{Name: "quarantined", View: extensionsShot(func(m *Picker) { m.SetFilter("mcp") })},
		tuishots.State{Name: "own-choice", View: extensionsShot(func(m *Picker) { m.SetFilter("cua") })},
		tuishots.State{Name: "folded-shelf", View: extensionsShot(func(m *Picker) { m.Refilter("shelf:providers") })},
		tuishots.State{Name: "builtins-open", View: extensionsShot(func(m *Picker) { m.builtinsOpen = true; m.rebuildShelves(); m.Refilter("run") })},
		tuishots.State{Name: "confirm-memory", View: extensionsShot(func(m *Picker) { m.Refilter("persistent-agent") }, shiftEnter)},
		tuishots.State{Name: "confirm-idle-compact", View: extensionsShot(func(m *Picker) { m.SetFilter("idle-compact") }, enter)},
		tuishots.State{Name: "confirm-warm", View: extensionsShot(func(m *Picker) { m.SetFilter("warm") }, shiftEnter)},
		tuishots.State{Name: "confirm-global", View: extensionsShot(func(m *Picker) { m.Refilter("cua") }, enter)},
		tuishots.State{Name: "confirm-session", View: extensionsShot(func(m *Picker) { m.Refilter("cua") }, shiftEnter)},
		tuishots.State{Name: "confirm-follow-global", View: extensionsShot(func(m *Picker) { m.Refilter("cua") }, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})},
		tuishots.State{Name: "saving", View: extensionsShot(func(m *Picker) { m.Refilter("cua") }, shiftEnter, enter)},
		tuishots.State{Name: "save-failed", View: func(w, h int) string {
			m := extensionsModel(w, h, nil)
			m.Refilter("cua")
			m, _ = m.Update(shiftEnter)
			m, _ = m.Update(enter)
			m, _ = m.Update(extensionToggledMsg{Gen: m.Generation, Err: errors.New("daemon refused the change")})
			return m.View()
		}},
		tuishots.State{Name: "notice", View: extensionsShot(func(m *Picker) {
			m.Notice = "Saved the global default. Reload sessions to apply it."
		})},
		tuishots.State{Name: "overridden-quarantined", View: extensionsShot(func(m *Picker) {
			*m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation, Extensions: append(m.Extensions, ExtensionItem{
				Name: "discord-extra", Shelf: "channels", Description: "a bot that answers in a channel", Enabled: true, Overridden: true, Quarantined: "token rejected on startup", Plugins: []string{"service"},
			})})
			m.Refilter("discord-extra")
		})},
		tuishots.State{Name: "reload-failed", View: func(w, h int) string {
			m := extensionsModel(w, h, nil)
			m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(w, h int) string {
			m := NewPicker(nil, "s")
			m.SetSize(w, h)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string {
			m := NewPicker(nil, "s")
			m.SetSize(w, h)
			m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(w, h int) string {
			m := NewPicker(nil, "s")
			m.SetSize(w, h)
			m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

func extensionsModel(width, height int, setup func(*Picker)) Picker {
	m := NewPicker(nil, "s")
	m.SetSize(width, height)
	m, _ = m.Update(PickerLoadedMsg{Gen: m.Generation, Extensions: []ExtensionItem{
		{Name: "rolling", Shelf: "memory", Summary: "one running summary + recent tail", Description: "Keep one running summary alongside the recent conversation.", GlobalEnabled: true},
		{Name: "coding-lcm", Shelf: "memory", Summary: "summaries tied to their sources", Description: "Linked summaries remain readable through the lcm tools.", Enabled: true, Overridden: true},
		{Name: "persistent-agent", Shelf: "memory", Summary: "its own memories, across days", Description: "Persistent memories across sessions and days."},
		{Name: "snapcompact", Shelf: "memory", Summary: "history as images, folds instantly", Description: "Compact history into rendered images."},
		{Name: "notes", Title: "compaction notes", Shelf: "memory", Summary: "notes it rewrites at each fold", Enabled: true, GlobalEnabled: true},
		{Name: "web-search", Shelf: "reach", Summary: "search via signed-in providers", Enabled: true, GlobalEnabled: true},
		{Name: "exa", Title: "Exa", Shelf: "reach", Summary: "exa as a search provider", Enabled: true, GlobalEnabled: true},
		{Name: "browser", Shelf: "reach", Summary: "drive chrome or chromium", Enabled: true, GlobalEnabled: true},
		{Name: "cua", Title: "desktop automation (cua-driver)", Shelf: "reach", Summary: "drive native desktop apps", Description: "Control native apps through cua-driver from Python.", Enabled: true, Overridden: true, PythonModules: []string{"cua"}},
		{Name: "remote", Shelf: "reach", Summary: "run its kernel on another machine", Enabled: true, GlobalEnabled: true},
		{Name: "colab", Shelf: "reach", Summary: "google colab gpu runtimes", Enabled: true, GlobalEnabled: true},
		{Name: "view", Shelf: "reach", Summary: "see its own diffs as images", Description: "Show the model its changes as highlighted images.", Enabled: true, GlobalEnabled: true, Plugins: []string{"tool"}, Tools: []string{"view_diff"}},
		{Name: "mcp", Title: "MCP servers", Shelf: "reach", Summary: "tool servers over mcp", Description: "Connect external tool servers.", GlobalEnabled: true, Quarantined: "failed to start: executable not found"},
		{Name: "editor-mcp", Shelf: "reach", Summary: "mcp servers your editor shares", Enabled: true, GlobalEnabled: true},
		{Name: "discord", Title: "Discord", Shelf: "channels", Summary: "a discord bot for the session"},
		{Name: "webhooks", Shelf: "channels", Summary: "signed requests wake a session"},
		{Name: "proxy", Shelf: "channels", Summary: "your models as an openai api"},
		{Name: "hooks", Shelf: "channels", Summary: "claude code style command hooks"},
		{Name: "codex", Shelf: "providers", Summary: "your chatgpt subscription", Enabled: true, GlobalEnabled: true},
		{Name: "claude", Shelf: "providers", Summary: "anthropic models", Enabled: true, GlobalEnabled: true},
		{Name: "openai", Shelf: "providers", Summary: "openai models", Enabled: true, GlobalEnabled: true},
		{Name: "vertex", Shelf: "providers", Summary: "google cloud models"},
		{Name: "warm", Shelf: "builtins", GlobalEnabled: true, Overridden: true},
		{Name: "idle-compact", Shelf: "builtins", Enabled: true, Overridden: true},
		{Name: "run", Shelf: "builtins", Summary: "run programs", Enabled: true, GlobalEnabled: true},
		{Name: "files", Shelf: "builtins", Summary: "read and edit files", Enabled: true, GlobalEnabled: true},
	}})
	if setup != nil {
		setup(&m)
	}
	return m
}

func extensionsShot(setup func(*Picker), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := extensionsModel(width, height, setup)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func (m *Picker) View() string { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func (m *CapabilityPage) View() string {
	return m.Page().Render(m.Width, m.Height, chrome.PageChrome())
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
