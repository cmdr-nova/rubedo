// The picker's keyboard state machine (search versus browsing, per-row effort
// picks, cap toggles) needs catalog shapes the e2e fake provider cannot serve,
// so these tests check what enter sends for each state.
package tui

import (
	"errors"
	"strings"
	"testing"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

var pickerProfiles = config.Profiles{
	Active: "work",
	Providers: map[string]config.Settings{
		"work":  {Extension: "openai", BaseURL: "https://work.example/v1", Model: "gpt-5", Protocol: "responses"},
		"codex": {Extension: "codex", Model: "gpt-5-codex", Protocol: "responses"},
	},
}

var reasoning = []string{"low", "medium", "high"}

func loadedPicker(t *testing.T) ModelPickerModel {
	t.Helper()
	m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
	m.SetSize(120, 30)
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{
		{ID: "gpt-4.1", Context: 1_047_576},
		{ID: "gpt-5", Efforts: reasoning, Context: 400_000, Output: 128_000, Input: []string{"text", "image"}},
		{ID: "o4-mini", Efforts: []string{"low", "medium"}},
	}})
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{
		{ID: "gpt-5-codex", Efforts: []string{"minimal", "low", "medium", "high"}},
	}})
	return m
}

func pickerKey(m ModelPickerModel, keys ...tea.KeyPressMsg) ModelPickerModel {
	for _, k := range keys {
		m, _ = m.Update(k)
	}
	return m
}

func typed(s string) tea.KeyPressMsg { return tea.KeyPressMsg{Code: tea.KeyExtended, Text: s} }

func chosen(t *testing.T, m ModelPickerModel) ModelPickerSelectMsg {
	t.Helper()
	_, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("enter chose nothing")
	}
	msg, ok := cmd().(ModelPickerSelectMsg)
	if !ok {
		t.Fatalf("enter sent %T", cmd())
	}
	return msg
}

// savedCaps presses a key that saves a cap change and returns the change it
// asked for, with the picker waiting on the daemon.
func savedCaps(t *testing.T, m ModelPickerModel, key tea.KeyPressMsg) (ModelPickerModel, daemon.ModelCapsRequest) {
	t.Helper()
	m, cmd := m.Update(key)
	if cmd == nil {
		t.Fatal("the key saved nothing")
	}
	ask, ok := cmd().(ModelPickerCapsMsg)
	if !ok || m.saving == nil {
		t.Fatalf("the key sent %T, saving %v", cmd(), m.saving)
	}
	return m, ask.Caps
}

// answered is the picker once the daemon has saved what it asked.
func answered(m ModelPickerModel) ModelPickerModel {
	m, _ = m.Update(modelCapsSavedMsg{Generation: m.Generation, ETag: "saved"})
	return m
}

func rowIDs(m ModelPickerModel) []string {
	ids := make([]string, len(m.rows))
	for i, r := range m.rows {
		ids[i] = r.profile + "/" + r.model.ID
		if r.typed {
			ids[i] = "typed:" + ids[i]
		}
	}
	return ids
}

func TestModelPickerArrowsStepEffortAndEnterSendsIt(t *testing.T) {
	m := loadedPicker(t)
	if got := chosen(t, m); got.Effort != "high" || got.Model != "gpt-5" || got.Provider != "work" {
		t.Fatalf("unchanged choice %+v, want the session's high effort", got)
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyLeft}, tea.KeyPressMsg{Code: tea.KeyLeft}, tea.KeyPressMsg{Code: tea.KeyLeft})
	if got := chosen(t, m); got.Effort != "low" {
		t.Fatalf("effort %q after stepping down past the end, want low", got.Effort)
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyRight})
	if got := chosen(t, m); got.Effort != "medium" {
		t.Fatalf("effort %q, want medium", got.Effort)
	}
	// Another row lacking the session's level shows the daemon's default,
	// and the first row keeps its pick.
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeyDown})
	if got := chosen(t, m); got.Model != "o4-mini" || got.Effort != "medium" {
		t.Fatalf("choice %+v, want o4-mini at medium", got)
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyUp}, tea.KeyPressMsg{Code: tea.KeyUp})
	if got := chosen(t, m); got.Effort != "medium" {
		t.Fatalf("first row forgot its pick: %+v", got)
	}
	// A model without levels sends none.
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeyRight})
	if got := chosen(t, m); got.Model != "gpt-4.1" || got.Effort != "" {
		t.Fatalf("choice %+v, want gpt-4.1 without effort", got)
	}
}

func TestModelPickerArrowsEditASearchUntilYouBrowse(t *testing.T) {
	m := loadedPicker(t)
	m = pickerKey(m, typed("codex"))
	if got := strings.Join(rowIDs(m), " "); got != "codex/gpt-5-codex typed:work/codex typed:codex/codex" {
		t.Fatalf("search rows %q", got)
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyLeft}, typed("x"))
	if m.search.Value() != "codexx" {
		t.Fatalf("left arrow did not reach the search: %q", m.search.Value())
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyBackspace}, tea.KeyPressMsg{Code: tea.KeyUp}, tea.KeyPressMsg{Code: tea.KeyLeft})
	if got := chosen(t, m); got.Model != "gpt-5-codex" || got.Effort != "medium" {
		t.Fatalf("after browsing, left should lower high to medium: %+v", got)
	}
}

func TestModelPickerOffersATypedIDToEveryProfileMissingIt(t *testing.T) {
	m := pickerKey(loadedPicker(t), typed("gpt-5-codex"))
	got := strings.Join(rowIDs(m), " ")
	if got != "codex/gpt-5-codex typed:work/gpt-5-codex" {
		t.Fatalf("rows %q", got)
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyDown})
	if got := chosen(t, m); got.Model != "gpt-5-codex" || got.Provider != "work" || got.Effort != "" {
		t.Fatalf("typed choice %+v", got)
	}
}

func TestModelPickerViewFitsEveryWidth(t *testing.T) {
	for _, size := range [][2]int{{30, 10}, {60, 20}, {80, 24}, {100, 30}, {160, 40}} {
		m := loadedPicker(t)
		m.SetSize(size[0], size[1])
		view := m.View()
		lines := strings.Split(view, "\n")
		if len(lines) > size[1] {
			t.Fatalf("%v: %d lines", size, len(lines))
		}
		for _, line := range lines {
			if w := ansi.StringWidth(line); w > size[0] {
				t.Fatalf("%v: line is %d cells wide: %q", size, w, ansi.Strip(line))
			}
		}
	}
}

func TestModelPickerTabSavesAModelsContextCap(t *testing.T) {
	tab := tea.KeyPressMsg{Code: tea.KeyTab}
	m := NewModelPickerModel(nil, pickerProfiles, "gpt-5-codex", "codex", "")
	m.SetSize(140, 30)
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{
		{ID: "gpt-6-astra", CapKey: "codex/gpt-6-astra", Context: 272_000, MaxContext: 872_000, Efforts: reasoning},
		{ID: "gpt-6-sol", CapKey: "codex/gpt-6-sol", Context: 272_000, MaxContext: 872_000, Raised: true},
		{ID: "gpt-5.5", CapKey: "codex/gpt-5.5", Context: 272_000},
	}})
	m = pickerKey(m, typed("astra"))
	if view := ansi.Strip(m.View()); !strings.Contains(view, "tab raises to 872k") || !strings.Contains(view, "272k tokens") {
		t.Fatalf("astra should offer to raise its cap:\n%s", view)
	}
	m.SetSize(100, 24)
	if view := ansi.Strip(m.View()); !strings.Contains(view, "to 872k") {
		t.Fatalf("a narrow pane should wrap the raise target, not cut it:\n%s", view)
	}
	m.SetSize(140, 30)
	m, asked := savedCaps(t, m, tab)
	if asked.CapKey != "codex/gpt-6-astra" || asked.Raise == nil || !*asked.Raise || asked.CompactAt != nil {
		t.Fatalf("tab asked to save %+v, want astra's cap raised", asked)
	}
	// Nothing changes on screen, and no key lands, until the daemon answers.
	if view := ansi.Strip(m.View()); !strings.Contains(view, "tab raises to 872k") || !strings.Contains(view, "saving…") {
		t.Fatalf("a cap waiting on the daemon should not show as saved:\n%s", view)
	}
	if _, cmd := m.Update(tab); cmd != nil {
		t.Fatal("a second save started while the first was waiting")
	}
	m = answered(m)
	if view := ansi.Strip(m.View()); !strings.Contains(view, "872k tokens") || !strings.Contains(view, "tab restores 272k") {
		t.Fatalf("a raised cap should show the larger window:\n%s", view)
	}

	// A saved raise shows as raised, and tab restores the default.
	clear := []tea.KeyPressMsg{{Code: tea.KeyBackspace}, {Code: tea.KeyBackspace}, {Code: tea.KeyBackspace}, {Code: tea.KeyBackspace}, {Code: tea.KeyBackspace}}
	sol := pickerKey(m, append(clear, typed("6-sol"))...)
	if view := ansi.Strip(sol.View()); !strings.Contains(view, "tab restores 272k") {
		t.Fatalf("sol's saved raise should show:\n%s", view)
	}
	sol, asked = savedCaps(t, sol, tab)
	if asked.CapKey != "codex/gpt-6-sol" || asked.Raise == nil || *asked.Raise {
		t.Fatalf("tab asked to save %+v, want sol's default window restored", asked)
	}

	// Nothing to raise, nothing to toggle.
	older := pickerKey(answered(sol), append(clear, typed("5.5"))...)
	if _, cmd := older.Update(tab); cmd != nil {
		t.Fatal("gpt-5.5 has no cap to raise, yet tab saved something")
	}
	if view := ansi.Strip(older.View()); strings.Contains(view, "tab raises") || strings.Contains(view, "tab cap") {
		t.Fatalf("gpt-5.5 has no cap to raise:\n%s", view)
	}
}

func windowedPicker() ModelPickerModel {
	m := NewModelPickerModel(nil, pickerProfiles, "gpt-5", "work", "high")
	m.SetSize(120, 30)
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{
		{ID: "gpt-5", CapKey: "work/gpt-5", Context: 400_000, CompactAt: 150_000},
	}})
	return m
}

func TestModelPickerCompactAtSavesTheWindowOnEnter(t *testing.T) {
	ctrlE := tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl}
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}

	// The field opens on the saved window; a new one replaces it and saves.
	m := pickerKey(windowedPicker(), ctrlE)
	if m.edit.Value() != "150k" {
		t.Fatalf("field opened on %q, want the saved 150k", m.edit.Value())
	}
	m.edit.SetValue("")
	m, asked := savedCaps(t, pickerKey(m, typed("100k")), enter)
	if m.editing || asked.CapKey != "work/gpt-5" || asked.CompactAt == nil || *asked.CompactAt != 100_000 || asked.Raise != nil {
		t.Fatalf("enter asked to save %+v (editing=%v), want a 100000 window for work/gpt-5", asked, m.editing)
	}
	if view := ansi.Strip(m.View()); !strings.Contains(view, "saving…") || !strings.Contains(view, "at 150k") {
		t.Fatalf("a window waiting on the daemon should not show as saved:\n%s", view)
	}
	m = answered(m)
	if view := ansi.Strip(m.View()); !strings.Contains(view, "at 100k") || !strings.Contains(view, "all sessions") {
		t.Fatalf("the saved window should show:\n%s", view)
	}

	// An empty field clears the saved window.
	m = pickerKey(m, ctrlE)
	m.edit.SetValue("")
	m, asked = savedCaps(t, m, enter)
	if asked.CompactAt == nil || *asked.CompactAt != 0 {
		t.Fatalf("compact at %v, want 0 to clear", asked.CompactAt)
	}
	if view := ansi.Strip(answered(m).View()); !strings.Contains(view, "model window") {
		t.Fatalf("a cleared window should follow the model:\n%s", view)
	}

	// Choosing the saved value back is no change, so nothing is saved.
	m = pickerKey(windowedPicker(), ctrlE)
	m, cmd := m.Update(enter)
	if cmd != nil || m.editing || m.saving != nil {
		t.Fatalf("the saved window was saved again (editing=%v)", m.editing)
	}
}

func TestModelPickerFailedWindowSaveKeepsTheSavedWindow(t *testing.T) {
	m := pickerKey(windowedPicker(), tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	m.edit.SetValue("100k")
	m, _ = savedCaps(t, m, tea.KeyPressMsg{Code: tea.KeyEnter})

	stale, _ := m.Update(modelCapsSavedMsg{Generation: m.Generation + 1, ETag: "other"})
	if stale.saving == nil || stale.rows[stale.cursor].model.CompactAt != 150_000 {
		t.Fatal("an answer for another picker settled this one")
	}
	failed, _ := m.Update(modelCapsSavedMsg{Generation: m.Generation, Err: errors.New("settings changed")})
	if failed.saving != nil || failed.Error == "" || failed.rows[failed.cursor].model.CompactAt != 150_000 {
		t.Fatalf("a refused save changed the row or lost the reason: saving=%v error=%q", failed.saving, failed.Error)
	}
	if _, cmd := failed.Update(tea.KeyPressMsg{Code: tea.KeyEnter}); cmd == nil {
		t.Fatal("the picker stayed locked after the refusal")
	}
}

func TestModelPickerCompactAtRefusesWhatItCannotCompactBelow(t *testing.T) {
	m := pickerKey(loadedPicker(t), tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	// gpt-5 has no catalog cap key here, so the window is the model's 400k.
	for _, text := range []string{"lots", "2m", "0"} {
		m.edit.SetValue(text)
		var cmd tea.Cmd
		m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if !m.editing || m.Error == "" || cmd != nil || m.saving != nil {
			t.Fatalf("%q was accepted (editing=%v)", text, m.editing)
		}
	}
	m = pickerKey(m, tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.editing || m.Error != "" {
		t.Fatalf("esc left the field open: editing=%v error=%q", m.editing, m.Error)
	}
}

func TestModelPickerCompactAtNeedsAKnownWindow(t *testing.T) {
	m := pickerKey(loadedPicker(t), tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	if r, _ := m.highlighted(); r.model.ID != "o4-mini" || m.editing {
		t.Fatalf("a model with no catalogued window opened the field (row %s)", r.model.ID)
	}
}

func TestCompactErrorKeepsTheEditKeysAtNarrowWidth(t *testing.T) {
	view := ansi.Strip(pickerShot(tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl}, tea.KeyPressMsg{Code: tea.KeyExtended, Text: "lots"}, tea.KeyPressMsg{Code: tea.KeyEnter})(70, 20))
	if !strings.Contains(view, "enter save") || !strings.Contains(view, "not lo") {
		t.Fatalf("a long compact error should keep the edit keys:\n%s", view)
	}
}
