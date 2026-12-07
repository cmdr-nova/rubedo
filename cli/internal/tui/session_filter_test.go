package tui

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
)

func TestSessionSearchTokensAreNotMatchedAsText(t *testing.T) {
	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "a", Title: "auth rewrite", Workspace: "/work/a"},
		{ID: "b", Title: "billing", Workspace: "/work/b"},
	}, nil)
	m.ensure()
	m.SearchInput.SetValue("auth -is:worktree is:pinned")
	m.applyFilter()
	var listed []string
	for _, item := range m.Filtered {
		listed = append(listed, item.ID)
	}
	if len(listed) != 1 || listed[0] != "a" {
		t.Fatalf("listed %q; the tokens should not count as words and only auth should match", listed)
	}
}

func TestSessionViewerFindsASessionByItsWorkingDirectoryName(t *testing.T) {
	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "proto", Title: "why is defaultBranch here", Workspace: "/work/.albedo/wt/tangled/ts-sdk-proto"},
		{ID: "other", Title: "unrelated", Workspace: "/work/projects/other"},
	}, nil)
	m.ensure()

	for _, step := range []struct {
		search string
		listed []string
	}{
		{"ts-sdk", []string{"proto"}},
		{"SDK-PROTO", []string{"proto"}},
		{"proto", []string{"proto"}},
		{"sdk-proto", []string{"proto"}},
	} {
		m.SearchInput.SetValue(step.search)
		m.applyFilter()
		var listed []string
		for _, item := range m.Filtered {
			listed = append(listed, item.ID)
		}
		if !slices.Equal(listed, step.listed) {
			t.Errorf("search %q listed %q, want %q", step.search, listed, step.listed)
		}
	}
}

func TestTypingAFilterTokenListsAgainOnlyWhenItChangesTheFilter(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	defer app.Chat.Close()

	for _, step := range []struct {
		search string
		relist bool
		tokens string
	}{
		{"", false, "-is:worktree -is:empty"},
		{"auth", true, ""},
		{"auth is:", false, ""},
		{"auth is:worktree", true, "is:worktree"},
		{"auth is:worktree ", false, "is:worktree"},
		{"auth is:pinned", true, "is:pinned"},
		{"", true, "-is:worktree -is:empty"},
	} {
		app.SessionPicker.SearchInput.SetValue(step.search)
		if got := app.relistForFilter() != nil; got != step.relist {
			t.Errorf("search %q: relisted %v, want %v", step.search, got, step.relist)
		}
		if got := strings.Join(app.listedFilter.Tokens(), " "); got != step.tokens {
			t.Errorf("search %q: listed under %q, want %q", step.search, got, step.tokens)
		}
	}
}

func TestSearchDropsTheSavedSessionFilter(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{SessionFilter: new("-is:worktree")}
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	defer app.Chat.Close()

	for _, step := range []struct{ query, tokens string }{
		{"", "-is:worktree"},
		{"ts-sdk", ""},
		{"ts-sdk is:children", "is:children"},
		{"ts-sdk -is:worktree", "-is:worktree"},
		{"is:children", "is:children"},
		{"", "-is:worktree"},
	} {
		app.SessionPicker.SearchInput.SetValue(step.query)
		filter, _ := app.sessionFilter()
		if got := strings.Join(filter.Tokens(), " "); got != step.tokens {
			t.Errorf("query %q: listed under %q, want %q", step.query, got, step.tokens)
		}
	}
}

func TestSessionViewerChipsFollowTheSearch(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{SessionFilter: new("-is:worktree")}

	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "proto", Title: "why is defaultBranch here", Workspace: "/work/.albedo/wt/tangled/ts-sdk-proto"},
	}, nil)
	m.ensure()
	m.syncChips()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "-is:worktree" {
		t.Fatalf("chips with no search = %q, want the saved default", got)
	}

	m.SearchInput.SetValue("ts-sdk")
	m.syncChips()
	m.applyFilter()
	if len(m.Filter) != 0 {
		t.Fatalf("chips while searching = %q, want none", chipTokens(m.Filter))
	}
	if !slices.ContainsFunc(m.Filtered, func(item PickerItem) bool { return item.ID == "proto" }) {
		t.Fatalf("searching ts-sdk did not list the worktree session: %+v", m.Filtered)
	}

	m.SearchInput.SetValue("")
	m.syncChips()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "-is:worktree" {
		t.Fatalf("chips after clearing the search = %q, want the saved default", got)
	}
}

func TestSessionFilterPreferenceKeepsTheOtherKeysAndTheDefault(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}
	path := filepath.Join(home, prefsFile)
	if err := os.WriteFile(path, []byte(`{"theme":"dusk"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	tokens := func(p terminalPrefs) string { return strings.Join(p.sessionFilter().Tokens(), " ") }
	for _, step := range []struct{ saved, tokens, file string }{
		{`"-is:archived"`, "-is:archived", `"sessionFilter": "-is:archived"`},
		{`""`, "", `"sessionFilter": ""`},
		{`null`, "-is:worktree -is:empty", ""},
	} {
		saved, err := saveTerminalPref(prefsSessionKey, json.RawMessage(step.saved))
		if err != nil {
			t.Fatal(err)
		}
		prefs = saved
		LoadPrefs()
		//nolint:gosec // G304: path is the temp prefs file created by this test.
		data, _ := os.ReadFile(path)
		if tokens(prefs) != step.tokens || !strings.Contains(string(data), `"theme": "dusk"`) || (step.file != "") != strings.Contains(string(data), "sessionFilter") || !strings.Contains(string(data), step.file) {
			t.Fatalf("after saving %s: filter %q, file %s", step.saved, tokens(prefs), data)
		}
	}
}

func TestSessionViewerTabCompletesAndEscDismissesFilterSuggestions(t *testing.T) {
	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{{ID: "a", Title: "auth", Workspace: "/work/a"}}, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'a', Text: "auth is:p"})
	if _, _, items := m.suggestions(); len(items) != 1 || items[0].Token != "is:pinned" {
		t.Fatalf("suggestions = %+v, want [is:pinned]", items)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if got := m.SearchInput.Value(); got != "auth " {
		t.Fatalf("after Tab: input=%q, want %q (token promoted to chips)", got, "auth ")
	}
	if m.TypedFilter().Pinned == nil || !*m.TypedFilter().Pinned {
		t.Fatalf("after Tab: TypedFilter=%+v, want Pinned=true", m.TypedFilter())
	}
	if len(m.Filtered) != 1 || m.Filtered[0].ID != "a" {
		t.Fatalf("Filtered after Tab = %+v, want session a immediately without extra input", m.Filtered)
	}

	m.SearchInput.SetValue("is:")
	m.SearchInput.CursorEnd()
	var cmd tea.Cmd
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if cmd != nil {
		t.Fatalf("Esc with open suggestions should dismiss them instead of cancelling")
	}
	if _, _, items := m.suggestions(); len(items) != 0 {
		t.Fatalf("suggestions should stay dismissed for unchanged query: %+v", items)
	}
}

func TestSessionViewerShowsArchivedWhenArchivedFilterIsActive(t *testing.T) {
	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.Filter = []daemon.FilterChip{{Token: "is:archived", Typed: true}}
	m.SetSessions([]daemon.Session{{ID: "arch", Title: "old work", Workspace: "/work/a", Archived: true}}, nil)
	m.ensure()
	var ids []string
	for _, item := range m.Filtered {
		ids = append(ids, item.ID)
	}
	if !slices.Contains(ids, "arch") {
		t.Fatalf("is:archived dropped archived session from Filtered: %q", ids)
	}
}

func TestConfigFormAllowsEmptySessionFilterAndNullReadsAsDefault(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}

	if err := os.WriteFile(filepath.Join(home, prefsFile), []byte(`{"sessionFilter": null}`), 0o600); err != nil {
		t.Fatal(err)
	}
	LoadPrefs()
	if prefs.SessionFilter != nil || strings.Join(prefs.sessionFilter().Tokens(), " ") != defaultSessionFilter {
		t.Fatalf("null sessionFilter in tui.json should keep default, got %v (%q)", prefs.SessionFilter, prefs.sessionFilter().Tokens())
	}

	section := terminalSection()
	setting := section.Fields[1]
	form := newConfigForm(configPlace{section: section, setting: setting})
	if problem := form.problem(); problem != "" {
		t.Fatalf("empty session filter should be allowed, got problem %q", problem)
	}
}

func TestSessionViewerFilterMenuTogglesTokens(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}

	m := viewerAt(time.Now())
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{{ID: "a", Title: "auth", Workspace: "/work/a"}}, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 't', Mod: tea.ModCtrl})
	if !m.filterMenu {
		t.Fatal("ctrl+t did not open filter menu")
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.filterMenu || m.SearchInput.Value() != "" || m.TypedFilter().Worktree == nil || !*m.TypedFilter().Worktree {
		t.Fatalf("after Enter on first menu item: open=%v query=%q typed=%+v", m.filterMenu, m.SearchInput.Value(), m.TypedFilter())
	}
}

func TestSessionViewerFilterMenuKeepsSelectionVisibleInShortTerminal(t *testing.T) {
	m := viewerAt(time.Now())
	m.SetSize(40, 7)
	m.filterMenu = true
	options := daemon.SessionFilterOptions()
	m.suggestIdx = len(options) - 1
	view := m.filterOverlay(m.Page().Render(m.Width, m.Height, pageTheme()))
	if !strings.Contains(view, options[len(options)-1].Token) {
		t.Fatalf("short filter menu did not show selected option %q", options[len(options)-1].Token)
	}
	if strings.Contains(view, options[0].Token) {
		t.Fatalf("short filter menu stayed at its first window after selection moved to the end")
	}
}

func TestSessionViewerArchiveClearsQueryAndRestoresFilterChips(t *testing.T) {
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = terminalPrefs{}

	m := viewerAt(time.Now())
	m.toggleMenuToken("is:pinned")
	m.SearchInput.SetValue("needle")
	m.filterMenu = true
	m.OpenArchive()
	if m.SearchInput.Value() != "" || m.filterMenu {
		t.Fatalf("opening archive left query %q or filter menu open=%v", m.SearchInput.Value(), m.filterMenu)
	}
	m.Filter = nil
	m.CloseArchive()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "-is:worktree is:pinned -is:empty" {
		t.Fatalf("closing archive restored filter chips %q", got)
	}
}

func chipTokens(chips []daemon.FilterChip) []string {
	out := make([]string, len(chips))
	for i, chip := range chips {
		out[i] = chip.Token
	}
	return out
}
