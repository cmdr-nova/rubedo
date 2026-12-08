package tui

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"

	tea "charm.land/bubbletea/v2"
)

// The private directory protects the draft even if an editor replaces its file.
// It survives editor/save failures and quitting; only save or explicit discard removes it.
type personaEditorProcess struct {
	editorProcess

	text, path string
	read       bool
}

func (m *PersonasPageModel) editorCmd() tea.Cmd {
	args, err := splitCommand(cmp.Or(os.Getenv("EDITOR"), os.Getenv("VISUAL"), "nano"))
	if err != nil || len(args) == 0 || args[0] == "" {
		gen, path := m.Generation, m.Draft.Path
		return func() tea.Msg {
			return personaEditorFinishedMsg{Gen: gen, Path: path, Err: errors.New("EDITOR must name an executable, with optional arguments")}
		}
	}
	process := &personaEditorProcess{
		//nolint:gosec // G204: spawns user-configured $EDITOR/$VISUAL command.
		editorProcess: editorProcess{exec.CommandContext(context.Background(), args[0], args[1:]...), m.Graphemes},
		text:          m.Draft.Text, path: m.Draft.Path,
	}
	gen := m.Generation
	return tea.Exec(process, func(err error) tea.Msg {
		return personaEditorFinishedMsg{Text: process.text, Path: process.path, Read: process.read, Err: err, Gen: gen}
	})
}

func removePersonaDraft(path string) {
	if path != "" {
		_ = os.RemoveAll(filepath.Dir(path))
	}
}

func discardPersonaDraftCmd(path string) tea.Cmd {
	return func() tea.Msg { removePersonaDraft(path); return nil }
}

func (p *personaEditorProcess) Run() error {
	if p.path == "" {
		directory, err := os.MkdirTemp("", "albedo-persona-*")
		if err != nil {
			return err
		}
		p.path = filepath.Join(directory, "persona.md")
		if err := os.WriteFile(p.path, []byte(p.text), 0o600); err != nil {
			return err
		}
	}
	p.Args = append(p.Args, p.path)
	commandErr, restoreErr := p.runAndRestore()
	// A failing editor can still have saved useful work. Read and retain it, but never save automatically.
	file, err := os.Open(p.path)
	if err != nil {
		return errors.Join(commandErr, restoreErr, err)
	}
	defer func() { _ = file.Close() }()
	const maxDocument = maxPersonaDocumentBytes
	data, err := io.ReadAll(io.LimitReader(file, maxDocument+1))
	if err == nil && len(data) > maxDocument {
		err = fmt.Errorf("persona draft is larger than %d bytes; shorten it in the editor", maxDocument)
	}
	if err == nil {
		p.text, p.read = string(data), true
	}
	return errors.Join(commandErr, restoreErr, err)
}
