// These tests catch folded headings moving behind later groups and filters
// losing hidden rows. The daemon tests cannot exercise terminal list state.
package extensions

import (
	"slices"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
)

func TestCacheChoiceWarnsOnlyAboutThePolicyItReplaces(t *testing.T) {
	m := extensionsModel(100, 30, nil)
	for _, tc := range []struct{ target, scope, warning string }{
		{"idle-compact", scopeGlobal, "This disables cache warming."},
		{"warm", scopeSession, "This disables idle compaction."},
		{"idle-compact", scopeSession, ""},
		{"warm", scopeInherit, ""},
	} {
		m.SetFilter(tc.target)
		m.askToggle(tc.scope)
		prompt := m.confirm.Prompt
		if !m.Confirming() || strings.Contains(prompt, "This disables") != (tc.warning != "") || !strings.Contains(prompt, tc.warning) {
			t.Errorf("unexpected %s confirmation for %s: %q", tc.scope, tc.target, prompt)
		}
		m.confirm.Dismiss()
	}
}

func TestExtensionShelvesKeepOrderAcrossFolding(t *testing.T) {
	m := extensionsModel(120, 30, nil)
	for range 2 {
		var groups []string
		for _, row := range m.VisibleRows() {
			group := row.Group
			if len(groups) == 0 || groups[len(groups)-1] != group {
				groups = append(groups, group)
			}
		}
		if !slices.Equal(groups, []string{"memory", "reach", "channels", "providers", "builtins"}) {
			t.Fatalf("shelves split or reordered: %v", groups)
		}
		m.Refilter("shelf:builtins")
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
	if rows := m.VisibleRows(); len(rows) != 2 || !rows[0].Heading {
		t.Fatal("filtered row lost its shelf heading")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'u', Mod: tea.ModCtrl})
	for _, row := range m.VisibleRows() {
		if row.Key == "codex" {
			t.Fatal("clearing filter unfolded providers")
		}
	}
}
