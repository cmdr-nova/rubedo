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
		shotState{"switching", pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) { m.Saving = true }))},
		shotState{"switch-failed", pickerShot(down, enter, pickerSet(func(m *ModelPickerModel) {
			m.Error = operationError(errors.New("the daemon could not reach the provider"), "Model settings error: ", "Model settings may have changed; check them before trying again.")
		}))},
	)
}

func pickerShot(keys ...tea.Msg) func(int, int) string {
	return func(width, height int) string {
		m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
		m.SetSize(width, height)
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{
			{ID: "gpt-4.1", CapKey: "work/gpt-4.1", Context: 1_047_576, Output: 32_768, Input: []string{"text", "image"}},
			{ID: "gpt-5", CapKey: "work/gpt-5", Efforts: reasoning, Context: 400_000, Output: 128_000, Input: []string{"text", "image"}},
			{ID: "o4-mini", CapKey: "work/o4-mini", Efforts: []string{"low", "medium"}, Context: 200_000, CompactAt: 150_000, Output: 100_000, Input: []string{"text"}},
			{ID: "mystery-1", CapKey: "work/mystery-1"},
		}})
		m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{
			{ID: "gpt-5-codex", CapKey: "codex/gpt-5-codex", Efforts: []string{"minimal", "low", "medium", "high"}, Context: 272_000, MaxContext: 872_000},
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
