package tui

import (
	"errors"
	"reflect"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/tui/chrome"
)

// Late reads, editor results and writes must not change a newer screen or draft.
func TestPersonasPageRejectsStaleResults(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaDraftShot(100, 24)
		m.Opening, m.Saving, m.Loading = true, true, true
		stale := m.Generation + rapid.IntRange(1, 1000).Draw(t, "generation gap")
		events := []tea.Msg{
			personasPageLoadedMsg{Gen: stale, Items: []daemon.Persona{{ID: "wrong"}}},
			personaEditLoadedMsg{Gen: stale, Definition: daemon.PersonaDefinition{ID: "wrong"}},
			personaEditorFinishedMsg{Gen: stale, Text: "wrong", Read: true, Path: "/wrong"},
			personaPageSavedMsg{Gen: stale},
		}
		for _, event := range rapid.SliceOfN(rapid.SampledFrom(events), 1, 20).Draw(t, "late replies") {
			before, draft := m, *m.Draft
			updated, cmd := m.Update(event)
			if cmd != nil || before.pageStatus != updated.pageStatus || before.Opening != updated.Opening || before.Draft != updated.Draft || !reflect.DeepEqual(before.Items, updated.Items) || !reflect.DeepEqual(draft, *updated.Draft) {
				t.Fatalf("late %T changed the page or its draft", event)
			}
			m = updated
		}
	})
}

func TestPersonasPageKeepsDraftAndValidatorAfterFailedSave(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaDraftShot(100, 24)
		text := rapid.StringMatching(`[a-zA-Z0-9 \n]{1,100}`).Draw(t, "edited body")
		m.Draft.Text, m.Saving = text, true
		before := *m.Draft
		m, cmd := m.Update(personaPageSavedMsg{Gen: m.Generation, Err: errors.New("conflict")})
		if !reflect.DeepEqual(before, *m.Draft) || m.Saving || !m.Loading || cmd == nil {
			t.Fatal("refused save lost the draft, rebased its validator, or skipped catalog refresh")
		}
		m, _ = m.Update(personasPageLoadedMsg{Gen: m.Generation, Items: []daemon.Persona{{ID: "reviewer", Revision: 9}}})
		if !reflect.DeepEqual(before, *m.Draft) || m.Error == "" {
			t.Fatal("catalog refresh overwrote the refused draft or hid its error")
		}
	})
}

func TestPersonasPageTypingNeverEditsOrChangesScope(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaPageShot(100, 24)
		text := rapid.StringMatching(`[a-z /?]{1,30}`).Draw(t, "filter")
		for _, r := range text {
			m, _ = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
			if m.Opening || m.Global || m.Draft != nil {
				t.Fatal("printable filter input acted on the catalog")
			}
		}
		if m.input.Value() != text {
			t.Fatalf("filter lost input: %q != %q", m.input.Value(), text)
		}
	})
}

func TestPersonasPageDiscardRequiresConfirmation(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaDraftShot(100, 24)
		m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
		for _, r := range rapid.SliceOfN(rapid.RuneFrom([]rune("yesno /?")), 1, 20).Draw(t, "stray keys") {
			var cmd tea.Cmd
			m, cmd = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
			if cmd != nil || m.Draft == nil || !m.confirm.Asking() {
				t.Fatal("stray key discarded a draft")
			}
		}
		m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
		if m.Draft == nil || m.confirm.Asking() {
			t.Fatal("cancel did not retain the draft")
		}
	})
}

// A failed/oversized editor read must not save the previous in-memory text and
// remove the only recovery copy of the newer edit.
func TestPersonaUnreadableEditCannotSavePreviousBuffer(t *testing.T) {
	m := personaDraftShot(100, 24)
	m.Opening = true
	m, _ = m.Update(personaEditorFinishedMsg{Gen: m.Generation, Path: m.Draft.Path, Read: false, Err: errors.New("draft too large")})
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd != nil || m.Saving || m.Draft == nil || m.Draft.Readable {
		t.Fatal("unreadable draft saved the older buffer")
	}
}

func TestPersonasPageLoadFailureKeepsRowsAndCursor(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaPageShot(100, 24)
		m.Cursor = rapid.IntRange(0, len(m.Items)-1).Draw(t, "cursor")
		before, _ := m.current()
		m.Loading = true
		m, _ = m.Update(personasPageLoadedMsg{Gen: m.Generation, Err: errors.New("offline")})
		after, _ := m.current()
		if before.ID != after.ID || len(m.Items) != 2 || !strings.Contains(m.View(), before.Name) {
			t.Fatal("failed refresh erased the previous catalog")
		}
	})
}

// Detail GET may fall back to global after a listed project head is archived.
func TestPersonasPageKeepsTheInspectedIdentity(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaPageShot(100, 24)
		m.Opening = true
		scope := rapid.SampledFrom([]string{"", "/workspace"}).Draw(t, "selected scope")
		def := daemon.PersonaDefinition{ID: "reviewer", Workspace: scope, Name: "Reviewer", Instructions: "Review.", Includes: []string{}}
		mismatch := rapid.IntRange(0, 2).Draw(t, "identity change")
		if mismatch == 1 {
			def.Workspace = scope + "/other"
		}
		if mismatch == 2 {
			def.ID = "other-reviewer"
		}
		m, cmd := m.Update(personaEditLoadedMsg{Gen: m.Generation, ID: "reviewer", Workspace: scope, Definition: def, ETag: "observed"})
		if mismatch == 0 {
			if m.Draft == nil || cmd == nil {
				t.Fatal("matching definition did not open")
			}
		} else if m.Draft != nil || cmd != nil || m.Opening || m.Error == "" {
			t.Fatal("detail fallback retargeted the edit")
		}
	})
}

func TestPersonaEditorFailureWithNoChangesCannotWriteARevision(t *testing.T) {
	m := personaDraftShot(100, 24)
	m.Draft.Original = m.Draft.Text
	m.Error = "editor failed after writing"
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.Saving || m.Draft != nil || cmd == nil || m.Notice != "No changes made." {
		t.Fatal("unchanged failed editor issued a catalog write")
	}
	// The fixture recovery path is not a real file; no cleanup command needs running.
}

func TestPersonaDraftSurvivesBackgroundSessionNavigation(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		initial := &daemon.Session{ID: "original", Workspace: "/workspace"}
		app := NewWorkspace(conn, Bootstrap{}, initial, initial.Workspace, false, nil)
		defer app.Chat.Close()
		app.PersonasPage = personaDraftShot(100, 24)
		app.State = AppStatePersonasPage
		draft := *app.PersonasPage.Draft
		created := daemon.Session{ID: "new", Workspace: "/workspace"}
		var event tea.Msg = sessionCreatedMsg{Gen: app.SessionGen, Session: created}
		if rapid.Bool().Draw(t, "side question") {
			event = ChatSideQuestionOpenMsg{SessionID: initial.ID, Generation: app.Chat.Generation, Session: created}
		}
		cmd := app.Client.Dispatch(event)
		if cmd != nil || app.State != AppStatePersonasPage || app.ActiveSession.ID != initial.ID || !reflect.DeepEqual(draft, *app.PersonasPage.Draft) {
			t.Fatal("background navigation hid the persona draft")
		}
		found := false
		for _, session := range app.Sessions {
			if session.ID == created.ID {
				found = true
			}
		}
		if !found {
			t.Fatal("background session was lost instead of listed")
		}
	})
}

// A typed command must work even when there is no autocomplete selection.
func TestTypedPersonasOpensManagerWithoutSendingPrompt(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{}, session, session.Workspace, false, nil)
	defer app.Chat.Close()
	var cmds []tea.Cmd
	app.Chat.submitInput("/personas", &cmds)
	if len(cmds) != 1 || len(app.Chat.pendingUsers) != 0 {
		t.Fatalf("typed /personas should emit one local command, got %d commands and %d pending turns", len(cmds), len(app.Chat.pendingUsers))
	}
	if load := app.Client.Dispatch(cmds[0]()); app.State != AppStatePersonasPage || load == nil {
		t.Fatal("typed /personas did not open the manager and start its catalog load")
	}
}

// Standalone rendering follows the gallery adapter; production paints Page via Client.
func (m *PersonasPageModel) View() string { return m.Page().Render(m.Width, m.Height, pageTheme()) }

func TestPersonasPageUsesClientFooter(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(40, 160).Draw(t, "width")
		m := personaPageShot(width, 24)
		switch rapid.IntRange(0, 4).Draw(t, "state") {
		case 1:
			m = personaDraftShot(width, 24)
		case 2:
			m.Saving = true
		case 3:
			m.Loading, m.Loaded = true, false
		case 4:
			m = personaDraftShot(width, 24)
			m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
		}
		calls := 0
		render := func(w int, _ []chrome.Hint, _ string, _ bool) string {
			calls++
			if w != width {
				t.Fatalf("footer width %d, want %d", w, width)
			}
			return "client-rendered-footer"
		}
		frame := m.PageWithFooter(render).Render(width, 24, pageTheme())
		if calls != 1 || !strings.Contains(frame, "client-rendered-footer") {
			t.Fatal("page bypassed the client's footer renderer")
		}
		if keys := m.Keys(width, render); calls != 2 || !strings.Contains(keys, "client-rendered-footer") {
			t.Fatal("shortcuts bypassed the client's footer renderer")
		}
	})
}
