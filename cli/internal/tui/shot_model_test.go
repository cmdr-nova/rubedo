package tui

import (
	"errors"

	"albedo/cli/internal/daemon"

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
	saved, refused := capsAnswer{}, capsAnswer{errors.New("settings changed")}
	tab := key(tea.KeyTab, 0)
	registerShots("model",
		shotState{"list", pickerShot()},
		shotState{"save-default-confirm", pickerShot(key('s', tea.ModCtrl))},
		shotState{"effort-profile-unsupported", pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("max")
		}))},
		shotState{"effort-legacy", pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "" }))},
		shotState{"effort-no-control", pickerShot(down, pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},
		shotState{"effort-default-known", pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "inherit" }))},
		shotState{"effort-fallback", pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "default"
			m.catalogs[0].models[0].DefaultEffortSource = "albedo"
			m.rows[0].model.DefaultEffortSource = "albedo"
		}))},
		shotState{"effort-model-default", pickerShot(pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},
		shotState{"effort-profile-override", pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}))},
		shotState{"effort-profile-bypass", pickerShot(pickerSet(func(m *ModelPickerModel) {
			m.Effort = "inherit"
			m.catalogs[0].settings.Effort = new("high")
		}), key('t', tea.ModCtrl))},
		shotState{"effort-unsupported", pickerShot(down, down)},
		shotState{"effort-default-unknown", pickerShot(down, down, pickerSet(func(m *ModelPickerModel) { m.Effort = "default" }))},

		shotState{"effort-selector-default", effortSelectorShot("inherit", "medium", "")},
		shotState{"effort-selector-profile", effortSelectorShot("inherit", "medium", "high")},
		shotState{"effort-selector-model", effortSelectorShot("default", "", "high")},
		shotState{"effort-selector-bypass", effortSelectorShot("default", "medium", "high")},
		shotState{"effort-selector-override", effortSelectorShot("high", "medium", "")},

		shotState{"blue-chat-saved", blueChatShot("daybreak_blue")},
		shotState{"blue-chat-standard", blueChatShot("")},
		shotState{"blue-supported", bluePickerShot("supported", "", "", false, "")},
		shotState{"blue-ineligible", bluePickerShot("unsupported", "", "", false, "")},
		shotState{"blue-unknown", bluePickerShot("unknown", "", "", false, "")},
		shotState{"blue-saved", bluePickerShot("supported", "daybreak_blue", "", false, "")},
		shotState{"blue-saved-unknown", bluePickerShot("unknown", "daybreak_blue", "", false, "")},
		shotState{"blue-filter", bluePickerShot("supported", "", "daybreak blue", false, "")},
		shotState{"blue-pending", bluePickerShot("supported", "", "daybreak blue", true, "")},
		shotState{"blue-refused", bluePickerShot("supported", "", "daybreak blue", false, "Daybreak Blue unavailable for selected account/model")},
		shotState{"compact-saved", pickerShot(down, down)},
		shotState{"compact-editing", pickerShot(edit)},
		shotState{"compact-typed", pickerShot(edit, text("100k"))},
		shotState{"compact-invalid", pickerShot(edit, text("2m"), enter)},
		shotState{"compact-garbled", pickerShot(edit, text("lots"), enter)},
		shotState{"compact-saving", pickerShot(edit, text("100k"), enter)},
		shotState{"compact-chosen", pickerShot(edit, text("100k"), enter, saved)},
		shotState{"compact-refused", pickerShot(edit, text("100k"), enter, refused)},
		shotState{"compact-edit-saved", pickerShot(down, down, edit)},
		shotState{"compact-cleared", pickerShot(append([]tea.Msg{down, down, edit}, append(backspaces(4), enter, saved)...)...)},
		shotState{"compact-no-window", pickerShot(down, down, down)},
		shotState{"cap-default", pickerShot(down, down, down, down)},
		shotState{"cap-saving", pickerShot(down, down, down, down, tab)},
		shotState{"cap-raised", pickerShot(down, down, down, down, tab, saved)},
		shotState{"filtering", pickerShot(text("mini"))},
		shotState{"no-match", pickerShot(text("zzz"))},
		shotState{"catalogs-loading", func(width, height int) string {
			m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
			m.SetSize(width, height)
			return m.View()
		}},
		shotState{"pretty", withNames(namesPretty, pickerShot())},
		shotState{"pretty-filter", withNames(namesPretty, pickerShot(text("codex")))},
		shotState{"pretty-effort-selector", withNames(namesPretty, effortSelectorShot("inherit", "medium", "high"))},
		shotState{"chat-name", namedChatShot},
		shotState{"pretty-chat", withNames(namesPretty, namedChatShot)},
		shotState{"lowercase", withNames(namesLowercase, pickerShot())},
		shotState{"lowercase-chat", withNames(namesLowercase, namedChatShot)},
		shotState{"switching", pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) { m.Saving = true }))},
		shotState{"switch-failed", pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) {
			m.Error = operationError(errors.New("the daemon could not reach the provider"), "Model settings error: ", "Model settings may have changed; check them before trying again.")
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
