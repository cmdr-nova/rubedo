//go:build unix

// Exercise the seam between real daemon definitions, Bubble Tea's editor
// handoff, and catalog PUT. Pure codec and state failures stay in unit tests.
package e2e

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui"
	tea "charm.land/bubbletea/v2"
)

type personaProgramState struct {
	Path, Error, Notice string
	Page, Ready, Draft  bool
}
type personaProgram struct {
	app    *tui.Workspace
	states chan personaProgramState
}

func (p *personaProgram) Init() tea.Cmd  { return p.app.Client.Init() }
func (p *personaProgram) View() tea.View { return p.app.Client.View() }
func (p *personaProgram) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	_, cmd := p.app.Client.Update(msg)
	page := p.app.PersonasPage
	state := personaProgramState{Page: p.app.State == tui.AppStatePersonasPage, Ready: page.Loaded && !page.Loading && !page.Opening && !page.Saving, Draft: page.Draft != nil, Error: page.Error, Notice: page.Notice}
	if page.Draft != nil {
		state.Path = page.Draft.Path
	}
	select {
	case p.states <- state:
	default:
	}
	return p, cmd
}

func TestTUIPersonaEditorPreservesSourceAndSession(t *testing.T) {
	providerRoute(t, echoReply)
	workspace := t.TempDir()
	source := filepath.Join(workspace, "reviewer.md")
	original := "---\nname: Careful reviewer\nincludes:\n  - block.md\n---\nOriginal instructions."
	if err := os.WriteFile(source, []byte(original), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(workspace, "block.md"), []byte("Shared instructions."), 0o600); err != nil {
		t.Fatal(err)
	}
	imported, _, importErr := daemon.ImportPersona(t.Context(), conn(t), workspace, source, "")
	if importErr != nil {
		t.Fatal(importErr)
	}
	session := daemonSession(t, newSession(t, workspace))
	session, selectErr := daemon.SelectSessionPersona(t.Context(), conn(t), session, "reviewer", false)
	if selectErr != nil {
		t.Fatal(selectErr)
	}

	editor := filepath.Join(t.TempDir(), "edit-persona")
	if err := os.WriteFile(editor, []byte("#!/bin/sh\nprintf '%s' \"$ALBEDO_PERSONA_EDIT_CONTENT\" > \"$1\"\n"), 0o700); err != nil { //nolint:gosec // test helper script must be executable for $EDITOR
		t.Fatal(err)
	}
	edited := "---\nname: Edited reviewer\ndescription: From the terminal\nmodel: null\neffort: inherit\nincludes:\n  - block.md\n---\nEdited instructions."
	t.Setenv("EDITOR", editor)
	t.Setenv("ALBEDO_PERSONA_EDIT_CONTENT", edited)

	driver := driveTUI(t, &session)
	observer := &personaProgram{app: driver.App, states: make(chan personaProgramState, 256)}
	input, writer, pipeErr := os.Pipe()
	if pipeErr != nil {
		t.Fatal(pipeErr)
	}
	program := tea.NewProgram(observer, tea.WithInput(input), tea.WithOutput(io.Discard))
	done := make(chan error, 1)
	go func() { _, err := program.Run(); done <- err }()
	var recovery string
	t.Cleanup(func() {
		program.Quit()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(10 * time.Second):
			program.Kill()
			t.Error("persona editor program did not stop")
		}
		_ = input.Close()
		_ = writer.Close()
		observer.app.Close()
		if recovery != "" {
			_ = os.RemoveAll(filepath.Dir(recovery))
		}
	})
	wait := func(accept func(personaProgramState) bool) personaProgramState {
		t.Helper()
		deadline := time.NewTimer(10 * time.Second)
		defer deadline.Stop()
		var last personaProgramState
		for {
			select {
			case last = <-observer.states:
				if last.Error != "" {
					t.Fatalf("persona editor failed: %s", last.Error)
				}
				if accept(last) {
					return last
				}
			case <-deadline.C:
				t.Fatalf("persona editor never reached expected state: %+v", last)
			}
		}
	}
	for _, r := range "/personas" {
		program.Send(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	// Dismiss autocomplete so Enter exercises the typed-command path.
	program.Send(tea.KeyPressMsg{Code: tea.KeyEscape})
	program.Send(tea.KeyPressMsg{Code: tea.KeyEnter})
	wait(func(s personaProgramState) bool { return s.Page && s.Ready && !s.Draft })
	program.Send(tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	staged := wait(func(s personaProgramState) bool { return s.Page && s.Ready && s.Draft && s.Path != "" })
	recovery = staged.Path
	before, _, err := daemon.GetPersona(t.Context(), conn(t), workspace, "reviewer")
	if err != nil || before.Revision != imported.Revision {
		t.Fatalf("editor exit saved before confirmation: %v %+v", err, before)
	}
	program.Send(tea.KeyPressMsg{Code: tea.KeyEnter})
	wait(func(s personaProgramState) bool {
		return s.Page && s.Ready && !s.Draft && strings.Contains(s.Notice, "Saved")
	})
	saved, _, err := daemon.GetPersona(t.Context(), conn(t), workspace, "reviewer")
	if err != nil {
		t.Fatal(err)
	}
	if saved.Name != "Edited reviewer" || saved.Instructions != "Shared instructions.\n\nEdited instructions." || len(saved.Includes) != 1 || saved.Includes[0] != "block.md" || saved.Revision <= imported.Revision {
		t.Fatalf("editor changed or flattened the wrong definition: %+v", saved)
	}
	if got, err := os.ReadFile(source); err != nil || string(got) != original { //nolint:gosec // reads test persona source file in temp workspace
		t.Fatalf("catalog edit wrote source file: %q %v", got, err)
	}
	if got := daemonSession(t, session.ID); got.AssistantName != "Careful reviewer" {
		t.Fatal("catalog save changed the pinned session")
	}
	if _, err := os.Stat(recovery); !os.IsNotExist(err) {
		t.Fatalf("successful save left recovery file %s: %v", recovery, err)
	}
}
