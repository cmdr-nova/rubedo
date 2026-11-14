// Source switching is a staged keyboard interaction. Daemon E2E cannot verify
// that previewing or cancelling it leaves the session's saved choice intact.
package tui

import (
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	tea "charm.land/bubbletea/v2"
	"strings"
	"testing"
)

func TestEffortSourceSwitchStagesAndAppliesOnlyOnEnter(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "effort-test", Provider: "work", Model: "reasoner", Effort: "inherit"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	defer m.Close()
	m.SetSize(70, 20)
	m.effortDefault, m.effortProfile = "medium", "high"
	toggle := tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl}
	m.openEffortSelector([]string{"low", "medium", "high"})
	m, _ = m.Update(toggle)
	if m.selectedEffort() != "default" || m.Effort != "inherit" {
		t.Fatal("previewing a model default must not save it")
	}
	m, cmd := m.Update(keyEsc)
	if cmd != nil || m.Effort != "inherit" {
		t.Fatal("escape must discard the source preview")
	}
	m.openEffortSelector([]string{"low", "medium", "high"})
	m, _ = m.Update(toggle)
	m, cmd = m.Update(keyEnter)
	if cmd == nil {
		t.Fatal("enter must apply the preview")
	}
	result, ok := cmd().(ChatExecuteCommandMsg)
	if !ok || result.Args != "default" {
		t.Fatalf("applied wrong choice: %#v", result)
	}
	// A second toggle restores profile inheritance even on a model with no
	// physical effort controls. This is how users can recover from an override.
	m.openEffortSelector(nil)
	m, _ = m.Update(toggle)
	m, _ = m.Update(toggle)
	_, cmd = m.Update(keyEnter)
	if got := cmd().(ChatExecuteCommandMsg).Args; got != "inherit" {
		t.Fatalf("did not restore profile: %q", got)
	}
}

func TestModelPickerSourceSwitchPreservesSearchAndWaitsForApply(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner", Effort: new("high")}}}
	m := NewModelPickerModel(nil, profiles, "reasoner", "work", "inherit")
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{{ID: "reasoner", DefaultEffort: "medium", Efforts: []string{"low", "medium", "high"}}}})
	m.search.SetValue("reason")
	m.refilter(true)
	m, cmd := m.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	row, ok := m.highlighted()
	if !ok || cmd != nil || m.effort(row) != "default" || m.Effort != "inherit" || m.search.Value() != "reason" {
		t.Fatal("source preview changed saved state or the search")
	}
	_, cmd = m.Update(keyEnter)
	applied, ok := cmd().(ModelPickerSelectMsg)
	if !ok || applied.Effort != "default" {
		t.Fatalf("wrong source on apply: %#v", applied)
	}
}

func TestModelPickerSavingDefaultsRequiresSeparateConfirmation(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner"}}}
	m := NewModelPickerModel(nil, profiles, "reasoner", "work", "high")
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "work", Models: []daemon.Model{{ID: "reasoner", Efforts: []string{"low", "high"}}}})
	_, cmd := m.Update(keyEnter)
	if cmd().(ModelPickerSelectMsg).MakeDefault {
		t.Fatal("enter must affect only the session")
	}
	save := tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl}
	m, cmd = m.Update(save)
	if cmd != nil || !m.confirm.asking() {
		t.Fatal("saving a profile default must ask first")
	}
	m, cmd = m.Update(keyEsc)
	if cmd != nil || m.confirm.asking() {
		t.Fatal("escape must cancel saving defaults")
	}
	m, _ = m.Update(save)
	_, cmd = m.Update(keyEnter)
	if !cmd().(ModelPickerSelectMsg).MakeDefault {
		t.Fatal("confirmation must dispatch the explicit save")
	}
}

func TestEffortResetSelectsTheActualDefaultLevel(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "reset-test", Provider: "work", Effort: "medium"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	defer m.Close()
	m.effortDefault, m.effortProfile = "low", "high"
	m.openEffortSelector([]string{"low", "medium", "high"})
	m, _ = m.Update(tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})
	if m.effortOptions[m.effortSelected] != "high" {
		t.Fatal("reset must select High itself, not a separate default row")
	}
	_, cmd := m.Update(keyEnter)
	if got := cmd().(ChatExecuteCommandMsg).Args; got != "inherit" {
		t.Fatalf("reset pinned a level rather than following the profile: %q", got)
	}
}

// Invalid profile defaults must remain inspectable without pretending that the
// target model supports them. Rendering and staged recovery belong to the TUI.
func TestUnsupportedInheritedEffortWarnsAndCanBypassProfile(t *testing.T) {
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{"work": {Model: "reasoner", Effort: new("high")}}}
	picker := NewModelPickerModel(nil, profiles, "reasoner", "work", "inherit")
	defer picker.Close()
	picker, _ = picker.Update(modelCatalogLoadedMsg{Generation: picker.Generation, Profile: "work", Models: []daemon.Model{{ID: "reasoner", CapKey: "work/reasoner", DefaultEffort: "medium", Efforts: []string{"low", "medium"}}}})
	row, _ := picker.highlighted()
	if !strings.Contains(picker.effortSource(row), "Unsupported") {
		t.Fatal("inherited unsupported tier was presented as valid")
	}
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	chat := NewChatModel(&daemon.Session{ID: "invalid-effort", Provider: "work", Model: "reasoner", Effort: "inherit"}, daemon.NewChatClient(conn, "invalid-effort"))
	defer chat.Close()
	chat.SetSize(80, 24)
	chat.effortDefault, chat.effortProfile = "medium", "high"
	chat.openEffortSelector([]string{"low", "medium"})
	if !strings.Contains(chat.effortSelectorView(), "Unsupported") || !strings.Contains(chat.effortSelectorDescription(), "Unsupported") {
		t.Fatal("selector concealed unsupported inherited effort")
	}
	chat, _ = chat.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	if chat.selectedEffort() != "default" || chat.Effort != "inherit" || strings.Contains(chat.effortSelectorDescription(), "Unsupported") {
		t.Fatal("model default bypass failed or mutated saved intent")
	}
}
