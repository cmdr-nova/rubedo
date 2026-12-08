package tui

import (
	"errors"
	"net/http"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"
	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

// capsAnswer is the daemon's reply to the cap change the picker is waiting on.
type capsAnswer struct{ err error }

// pickerSet is what the app does to the picker from outside, between keys.
type pickerSet func(*ModelPickerModel)

// The /model picker's screenshot states, centered on the compaction window a
// model can be given for every session.
func init() {
	key := func(code rune, mod tea.KeyMod) tea.Msg { return tea.KeyPressMsg{Code: code, Mod: mod} }
	edit := key('e', tea.ModCtrl)
	enter := key(tea.KeyEnter, 0)
	down := key(tea.KeyDown, 0)
	text := func(s string) tea.Msg { return tea.KeyPressMsg{Code: tea.KeyExtended, Text: s} }
	backspaces := func(n int) []tea.Msg {
		keys := make([]tea.Msg, n)
		for i := range keys {
			keys[i] = key(tea.KeyBackspace, 0)
		}
		return keys
	}
	saved, refused := capsAnswer{}, capsAnswer{&daemon.APIError{
		StatusCode: http.StatusPreconditionFailed,
		Code:       "precondition_failed",
		Message:    "These settings changed since you loaded them. Reload this settings group before applying your edits again.",
	}}
	tab := key(tea.KeyTab, 0)
	tuishots.Register("model",
		tuishots.State{Name: "list", View: pickerShot()},
		tuishots.State{Name: "save-default-confirm", View: pickerShot(key('s', tea.ModCtrl))},
		tuishots.State{Name: "effort-profile-unsupported", View: pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("max")
		}))},
		tuishots.State{Name: "effort-legacy", View: pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "" }))},
		tuishots.State{Name: "effort-no-control", View: pickerShot(down, pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},
		tuishots.State{Name: "effort-default-known", View: pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "inherit" }))},
		tuishots.State{Name: "effort-fallback", View: pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "default"
			m.catalogs[0].models[0].DefaultEffortSource = "albedo"
			m.rows[0].model.DefaultEffortSource = "albedo"
		}))},
		tuishots.State{Name: "effort-model-default", View: pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},
		tuishots.State{Name: "effort-profile-override", View: pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}))},
		tuishots.State{Name: "effort-profile-bypass", View: pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}), key('t', tea.ModCtrl))},
		tuishots.State{Name: "effort-unsupported", View: pickerShot(down, down)},
		tuishots.State{Name: "effort-default-unknown", View: pickerShot(down, down, pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},

		tuishots.State{Name: "effort-selector-default", View: effortSelectorShot("inherit", "medium", "")},
		tuishots.State{Name: "effort-selector-profile", View: effortSelectorShot("inherit", "medium", "high")},
		tuishots.State{Name: "effort-selector-model", View: effortSelectorShot("default", "", "high")},
		tuishots.State{Name: "effort-selector-bypass", View: effortSelectorShot("default", "medium", "high")},
		tuishots.State{Name: "effort-selector-override", View: effortSelectorShot("high", "medium", "")},

		tuishots.State{Name: "blue-chat-saved", View: blueChatShot("daybreak_blue")},
		tuishots.State{Name: "blue-chat-standard", View: blueChatShot("")},
		tuishots.State{Name: "blue-supported", View: bluePickerShot("supported", "", "", false, "")},
		tuishots.State{Name: "blue-ineligible", View: bluePickerShot("unsupported", "", "", false, "")},
		tuishots.State{Name: "blue-unknown", View: bluePickerShot("unknown", "", "", false, "")},
		tuishots.State{Name: "blue-saved", View: bluePickerShot("supported", "daybreak_blue", "", false, "")},
		tuishots.State{Name: "blue-saved-unknown", View: bluePickerShot("unknown", "daybreak_blue", "", false, "")},
		tuishots.State{Name: "blue-filter", View: bluePickerShot("supported", "", "daybreak blue", false, "")},
		tuishots.State{Name: "blue-pending", View: bluePickerShot("supported", "", "daybreak blue", true, "")},
		tuishots.State{Name: "blue-refused", View: bluePickerShot("supported", "", "daybreak blue", false, "Daybreak Blue unavailable for selected account/model")},
		tuishots.State{Name: "compact-saved", View: pickerShot(down, down)},
		tuishots.State{Name: "compact-editing", View: pickerShot(edit)},
		tuishots.State{Name: "compact-typed", View: pickerShot(edit, text("100k"))},
		tuishots.State{Name: "compact-invalid", View: pickerShot(edit, text("2m"), enter)},
		tuishots.State{Name: "compact-garbled", View: pickerShot(edit, text("lots"), enter)},
		tuishots.State{Name: "compact-saving", View: pickerShot(edit, text("100k"), enter)},
		tuishots.State{Name: "compact-chosen", View: pickerShot(edit, text("100k"), enter, saved)},
		tuishots.State{Name: "compact-refused", View: pickerShot(edit, text("100k"), enter, refused)},
		tuishots.State{Name: "compact-edit-saved", View: pickerShot(down, down, edit)},
		tuishots.State{Name: "compact-cleared", View: pickerShot(append([]tea.Msg{down, down, edit}, append(backspaces(4), enter, saved)...)...)},
		tuishots.State{Name: "compact-no-window", View: pickerShot(down, down, down)},
		tuishots.State{Name: "cap-default", View: pickerShot(down, down, down, down)},
		tuishots.State{Name: "cap-saving", View: pickerShot(down, down, down, down, tab)},
		tuishots.State{Name: "cap-raised", View: pickerShot(down, down, down, down, tab, saved)},
		tuishots.State{Name: "filtering", View: pickerShot(text("mini"))},
		tuishots.State{Name: "no-match", View: pickerShot(text("zzz"))},
		tuishots.State{Name: "catalogs-loading", View: func(width, height int) string {
			m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "pretty", View: withNames(namesPretty, pickerShot())},
		tuishots.State{Name: "pretty-filter", View: withNames(namesPretty, pickerShot(text("codex")))},
		tuishots.State{Name: "pretty-effort-selector", View: withNames(namesPretty, effortSelectorShot("inherit", "medium", "high"))},
		tuishots.State{Name: "chat-name", View: namedChatShot},
		tuishots.State{Name: "pretty-chat", View: withNames(namesPretty, namedChatShot)},
		tuishots.State{Name: "lowercase", View: withNames(namesLowercase, pickerShot())},
		tuishots.State{Name: "lowercase-chat", View: withNames(namesLowercase, namedChatShot)},
		tuishots.State{Name: "switching", View: pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) { m.Saving = true }))},
		tuishots.State{Name: "switch-failed", View: pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) {
			m.Error = chrome.OperationError(errors.New("the daemon could not reach the provider"), "Model settings error: ", "Model settings may have changed. Check them before trying again.")
		}))},
	)
}

func blueChatShot(access string) func(int, int) string {
	return func(width, height int) string {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: "high", CyberAccess: access}
		m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		defer m.Close()
		m.SetSize(width, height)
		return m.View()
	}
}

func namedChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: "xhigh"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	defer m.Close()
	m.SetSize(width, height)
	m, _ = m.Update(chatModelNameMsg{SessionID: m.SessionID, Generation: m.Generation, Profile: m.Provider, Model: m.Model, Label: "GPT-5 Codex"})
	return m.View()
}

func bluePickerShot(status, saved, query string, pending bool, failure string) func(int, int) string {
	return func(width, height int) string {
		m := NewModelPickerModel(nil, pickerProfiles, "gpt-5-codex", "codex", "high")
		defer m.Close()
		m.SessionID, m.CyberAccess = "shot-session", saved
		m.SetSize(width, height)
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{
			{ID: "gpt-5-codex", CyberStatus: status, CyberDetail: "Selected account could not be verified; retry when connected.", Efforts: reasoning, Context: 272000},
		}})
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{{ID: "gpt-5", CyberStatus: "unsupported", Efforts: reasoning, Context: 400000}}})
		m.search.SetValue(query)
		m.refilter(true)
		m.Saving, m.Error = pending, failure
		return m.View()
	}
}

func withNames(names nameStyle, draw func(int, int) string) func(int, int) string {
	return func(width, height int) string {
		before := prefs
		defer func() { prefs = before }()
		prefs.Names = names
		return draw(width, height)
	}
}

func pickerShot(keys ...tea.Msg) func(int, int) string {
	return func(width, height int) string {
		m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
		m.SetSize(width, height)
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{
			{ID: "gpt-4.1", CapKey: "work/gpt-4.1", Context: 1_047_576, Output: 32_768, Input: []string{"text", "image"}},
			{ID: "gpt-5", Label: "GPT-5", DefaultEffort: "medium", CapKey: "work/gpt-5", Efforts: reasoning, Context: 400_000, Output: 128_000, Input: []string{"text", "image"}},
			{ID: "o4-mini", CapKey: "work/o4-mini", Efforts: []string{"low", "medium"}, Context: 200_000, CompactAt: 150_000, Output: 100_000, Input: []string{"text"}},
			{ID: "mystery-1", CapKey: "work/mystery-1"},
		}})
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{
			{ID: "gpt-5-codex", Label: "GPT-5 Codex", CapKey: "codex/gpt-5-codex", Efforts: []string{"minimal", "low", "medium", "high"}, Context: 272_000, MaxContext: 872_000},
		}})
		for _, k := range keys {
			if set, ok := k.(pickerSet); ok {
				set(&m)
				continue
			}
			if answer, ok := k.(capsAnswer); ok {
				m, _ = m.Update(modelCapsSavedMsg{Generation: m.Generation, ETag: "saved", Err: answer.err})
				continue
			}
			m, _ = m.Update(k)
		}
		return m.View()
	}
}

func effortSelectorShot(choice, modelDefault, profile string) func(int, int) string {
	return func(width, height int) string {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: choice}
		m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		defer m.Close()
		m.SetSize(width, height)
		m.effortDefault, m.effortProfile = modelDefault, profile
		m.openEffortSelector([]string{"low", "medium", "high", "xhigh"})
		return m.View()
	}
}
