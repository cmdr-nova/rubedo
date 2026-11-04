// These tests catch folded headings moving behind later groups and filters
// losing hidden rows. The daemon tests cannot exercise terminal list state.
package tui

import (
	"slices"
	"testing"

	tea "charm.land/bubbletea/v2"
)

func TestExtensionShelvesKeepOrderAcrossFolding(t *testing.T) {
	m := extensionsModel(120, 30, nil)
	for range 2 {
		var groups []string
		for _, shown := range m.shown {
			group := m.rows[shown.row].group
			if len(groups) == 0 || groups[len(groups)-1] != group {
				groups = append(groups, group)
			}
		}
		if !slices.Equal(groups, []string{"memory", "reach", "channels", "providers", "builtins"}) {
			t.Fatalf("shelves split or reordered: %v", groups)
		}
		m.refilter("shelf:builtins")
		m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	}
}

func TestExtensionFilterIncludesFoldedRowsAndRestoresFolds(t *testing.T) {
	m := extensionsModel(120, 30, nil)
	m, _ = m.Update(tea.PasteMsg{Content: "codex"})
	ext, ok := m.current()
	if !ok || ext.Name != "codex" {
		t.Fatalf("filter did not reach folded provider: %v", ext.Name)
	}
	if len(m.shown) != 2 || !m.rows[m.shown[0].row].heading {
		t.Fatal("filtered row lost its shelf heading")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'u', Mod: tea.ModCtrl})
	for _, shown := range m.shown {
		if m.rows[shown.row].key == "codex" {
			t.Fatal("clearing filter unfolded providers")
		}
	}
}
