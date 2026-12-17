package personas

import (
	"errors"
	"reflect"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/property"
)

// Late reads, editor results and writes must not change a newer screen or draft.
func TestPersonasPageRejectsStaleResults(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaDraftShot(100, 24)
		m.opening, m.Saving, m.Loading = true, true, true
		stale := m.Generation + rapid.IntRange(1, 1000).Draw(t, "generation gap")
		events := []tea.Msg{
			personasPageLoadedMsg{Gen: stale, Items: []daemon.Persona{{ID: "wrong"}}},
			personaEditLoadedMsg{Gen: stale, Definition: daemon.PersonaDefinition{ID: "wrong"}},
			personaEditorFinishedMsg{Gen: stale, Text: "wrong", Read: true, Path: "/wrong"},
			personaPageSavedMsg{Gen: stale},
		}
		for _, event := range rapid.SliceOfN(rapid.SampledFrom(events), 1, 20).Draw(t, "late replies") {
			before, draft := m, *m.draft
			updated, cmd := m.Update(event)
			if cmd != nil || before.PageStatus != updated.PageStatus || before.opening != updated.opening || before.draft != updated.draft || !reflect.DeepEqual(before.items, updated.items) || !reflect.DeepEqual(draft, *updated.draft) {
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
		m.draft.Text, m.Saving = text, true
		before := *m.draft
		m, cmd := m.Update(personaPageSavedMsg{Gen: m.Generation, Err: errors.New("conflict")})
		if !reflect.DeepEqual(before, *m.draft) || m.Saving || !m.Loading || cmd == nil {
			t.Fatal("refused save lost the draft, rebased its validator, or skipped catalog refresh")
		}
		m, _ = m.Update(personasPageLoadedMsg{Gen: m.Generation, Items: []daemon.Persona{{ID: "reviewer", Revision: 9}}})
		if !reflect.DeepEqual(before, *m.draft) || m.Error == "" {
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
			if m.opening || m.global || m.draft != nil {
				t.Fatal("printable filter input acted on the catalog")
			}
		}
		if m.FilterText() != text {
			t.Fatalf("filter lost input: %q != %q", m.FilterText(), text)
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
			if cmd != nil || m.draft == nil || !m.confirm.Asking() {
				t.Fatal("stray key discarded a draft")
			}
		}
		m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
		if m.draft == nil || m.confirm.Asking() {
			t.Fatal("cancel did not retain the draft")
		}
	})
}

// A failed/oversized editor read must not save the previous in-memory text and
// remove the only recovery copy of the newer edit.
func TestPersonaUnreadableEditCannotSavePreviousBuffer(t *testing.T) {
	m := personaDraftShot(100, 24)
	m.opening = true
	m, _ = m.Update(personaEditorFinishedMsg{Gen: m.Generation, Path: m.draft.Path, Read: false, Err: errors.New("draft too large")})
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd != nil || m.Saving || m.draft == nil || m.draft.Readable {
		t.Fatal("unreadable draft saved the older buffer")
	}
}

func TestPersonasPageLoadFailureKeepsRowsAndCursor(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaPageShot(100, 24)
		m.Cursor = rapid.IntRange(0, len(m.items)-1).Draw(t, "cursor")
		before, _ := m.current()
		m.Loading = true
		m, _ = m.Update(personasPageLoadedMsg{Gen: m.Generation, Err: errors.New("offline")})
		after, _ := m.current()
		if before.ID != after.ID || len(m.items) != 2 || !strings.Contains(m.view(), before.Name) {
			t.Fatal("failed refresh erased the previous catalog")
		}
	})
}

// Detail GET may fall back to global after a listed project head is archived.
func TestPersonasPageKeepsTheInspectedIdentity(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := personaPageShot(100, 24)
		m.opening = true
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
			if m.draft == nil || cmd == nil {
				t.Fatal("matching definition did not open")
			}
		} else if m.draft != nil || cmd != nil || m.opening || m.Error == "" {
			t.Fatal("detail fallback retargeted the edit")
		}
	})
}

func TestPersonaEditorFailureWithNoChangesCannotWriteARevision(t *testing.T) {
	m := personaDraftShot(100, 24)
	m.draft.Original = m.draft.Text
	m.Error = "editor failed after writing"
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.Saving || m.draft != nil || cmd == nil || m.Notice != "No changes made." {
		t.Fatal("unchanged failed editor issued a catalog write")
	}
	// The fixture recovery path is not a real file; no cleanup command needs running.
}

// Standalone rendering follows the gallery adapter; production paints Page via Client.
func (m *PageModel) view() string { return m.page().Render(m.Width, m.Height, chrome.PageChrome()) }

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
			m.Loading, m.loaded = true, false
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
		frame := m.PageWithFooter(render).Render(width, 24, chrome.PageChrome())
		if calls != 1 || !strings.Contains(frame, "client-rendered-footer") {
			t.Fatal("page bypassed the client's footer renderer")
		}
		if keys := m.Keys(width, render); calls != 2 || !strings.Contains(keys, "client-rendered-footer") {
			t.Fatal("shortcuts bypassed the client's footer renderer")
		}
	})
}

func TestPersonaEntrySanitizesDynamicText(t *testing.T) {
	model := "\x1b[45mclaude\x07"
	effort := "\x1b[2Jhigh"
	entry := personaEntry(daemon.Persona{
		ID:          "\x1b[45mrev\x07",
		Name:        "\x1b]0;spoof\x07Reviewer\x1b[45m",
		Description: "\x1b[2JLine A\nLine B\x07",
		Model:       &model,
		Effort:      &effort,
		Revision:    2,
	})
	raw := strings.Join(entry.Detail(60), "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("personaEntry leaked %q in %q", bad, raw)
		}
	}
	// Trusted bold styling on the persona title must survive wrapping.
	if !strings.Contains(raw, chrome.DefaultStyles.Bold.Render("Reviewer")) {
		t.Fatalf("personaEntry lost Bold styling on title:\n%q", raw)
	}
	plain := ansi.Strip(raw)
	for _, want := range []string{"Reviewer", "ID: rev", "Model: claude", "Reasoning: high", "Line A\nLine B"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("personaEntry missing %q:\n%s", want, plain)
		}
	}
}
