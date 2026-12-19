package sessions

import (
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
)

func TestSessionSearchTokensAreNotMatchedAsText(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "a", Title: "auth rewrite", Workspace: "/work/a"},
		{ID: "b", Title: "billing", Workspace: "/work/b"},
	}, nil)
	m.ensure()
	m.SearchInput.SetValue("auth -is:worktree is:pinned")
	m.ApplyFilter()
	var listed []string
	for _, item := range m.Filtered {
		listed = append(listed, item.ID)
	}
	if len(listed) != 1 || listed[0] != "a" {
		t.Fatalf("listed %q; the tokens should not count as words and only auth should match", listed)
	}
}

func TestSessionViewerFindsASessionByItsWorkingDirectoryName(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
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
		m.ApplyFilter()
		var listed []string
		for _, item := range m.Filtered {
			listed = append(listed, item.ID)
		}
		if !slices.Equal(listed, step.listed) {
			t.Errorf("search %q listed %q, want %q", step.search, listed, step.listed)
		}
	}
}

func TestSessionViewerChipsFollowTheSearch(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
	m.saved = func() daemon.SessionFilter { _, filter := daemon.ParseSessionQuery("-is:worktree"); return filter }
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "proto", Title: "why is defaultBranch here", Workspace: "/work/.albedo/wt/tangled/ts-sdk-proto"},
	}, nil)
	m.ensure()
	m.SyncChips()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "-is:worktree" {
		t.Fatalf("chips with no search = %q, want the saved default", got)
	}

	m.SearchInput.SetValue("ts-sdk")
	m.SyncChips()
	m.ApplyFilter()
	if len(m.Filter) != 0 {
		t.Fatalf("chips while searching = %q, want none", chipTokens(m.Filter))
	}
	if !slices.ContainsFunc(m.Filtered, func(item widgets.PickerItem) bool { return item.ID == "proto" }) {
		t.Fatalf("searching ts-sdk did not list the worktree session: %+v", m.Filtered)
	}

	m.SearchInput.SetValue("")
	m.SyncChips()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "-is:worktree" {
		t.Fatalf("chips after clearing the search = %q, want the saved default", got)
	}
}

func TestSessionViewerTabCompletesAndEscDismissesFilterSuggestions(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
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
	m := viewerAt(time.Unix(1_700_000_000, 0))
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

func TestSessionViewerFilterMenuTogglesTokens(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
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
	m := viewerAt(time.Unix(1_700_000_000, 0))
	m.SetSize(40, 7)
	m.filterMenu = true
	options := daemon.SessionFilterOptions()
	m.suggestIdx = len(options) - 1
	view := m.FilterOverlay(m.Page().Render(m.Width, m.Height, chrome.PageChrome()))
	if !strings.Contains(view, options[len(options)-1].Token) {
		t.Fatalf("short filter menu did not show selected option %q", options[len(options)-1].Token)
	}
	if strings.Contains(view, options[0].Token) {
		t.Fatalf("short filter menu stayed at its first window after selection moved to the end")
	}
}

func TestSessionViewerArchiveClearsQueryAndRestoresFilterChips(t *testing.T) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
	m.toggleMenuToken("is:pinned")
	m.SearchInput.SetValue("needle")
	m.filterMenu = true
	m.OpenArchive()
	if m.SearchInput.Value() != "" || m.filterMenu {
		t.Fatalf("opening archive left query %q or filter menu open=%v", m.SearchInput.Value(), m.filterMenu)
	}
	m.Filter = nil
	m.CloseArchive()
	if got := strings.Join(chipTokens(m.Filter), " "); got != "is:pinned -is:children -is:empty" {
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
