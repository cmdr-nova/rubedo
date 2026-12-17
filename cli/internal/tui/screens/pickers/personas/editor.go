package personas

import (
	"cmp"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// The private directory protects the draft even if an editor replaces its file.
// It survives editor/save failures and quitting; only save or explicit discard removes it.
type personaEditorProcess struct {
	*exec.Cmd

	text, path string
	graphemes  bool
	read       bool
}

func (p *personaEditorProcess) SetStdin(r io.Reader)  { p.Stdin = r }
func (p *personaEditorProcess) SetStdout(w io.Writer) { p.Stdout = w }
func (p *personaEditorProcess) SetStderr(w io.Writer) { p.Stderr = w }

func (m *PageModel) editorCmd() tea.Cmd {
	args, err := splitCommand(cmp.Or(os.Getenv("EDITOR"), os.Getenv("VISUAL"), "nano"))
	if err != nil || len(args) == 0 || args[0] == "" {
		gen, path := m.Generation, m.draft.Path
		return func() tea.Msg {
			return personaEditorFinishedMsg{Gen: gen, Path: path, Err: errors.New("EDITOR must name an executable, with optional arguments")}
		}
	}
	if m.editorCommand == nil {
		gen, path := m.Generation, m.draft.Path
		return func() tea.Msg {
			return personaEditorFinishedMsg{Gen: gen, Path: path, Err: errors.New("editor command launcher is unavailable")}
		}
	}
	process := &personaEditorProcess{
		Cmd:       m.editorCommand(args[0], args[1:]...),
		graphemes: m.graphemes,
		text:      m.draft.Text,
		path:      m.draft.Path,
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
	const maxDocument = maxDocumentBytes
	data, err := io.ReadAll(io.LimitReader(file, maxDocument+1))
	if err == nil && len(data) > maxDocument {
		err = fmt.Errorf("persona draft is larger than %d bytes; shorten it in the editor", maxDocument)
	}
	if err == nil {
		p.text, p.read = string(data), true
	}
	return errors.Join(commandErr, restoreErr, err)
}

func (p *personaEditorProcess) runAndRestore() (commandErr, restoreErr error) {
	commandErr = p.Cmd.Run()
	restore := "\r"
	if p.graphemes {
		restore += ansi.SetModeUnicodeCore
	}
	written, err := io.WriteString(p.Stdout, restore)
	if err == nil && written != len(restore) {
		err = io.ErrShortWrite
	}
	if err != nil {
		restoreErr = fmt.Errorf("could not restore terminal output after the editor: %w", err)
	}
	return commandErr, restoreErr
}

// splitCommand splits a command line on spaces, honouring single and double
// quotes and backslash escapes, without invoking a shell.
func splitCommand(line string) ([]string, error) {
	var args []string
	var current strings.Builder
	inArg, quote, escaped := false, rune(0), false
	for _, r := range line {
		switch {
		case escaped:
			current.WriteRune(r)
			escaped = false
		case r == '\\' && quote != '\'':
			escaped, inArg = true, true
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				current.WriteRune(r)
			}
		case r == '\'' || r == '"':
			quote, inArg = r, true
		case r == ' ' || r == '\t':
			if inArg {
				args = append(args, current.String())
				current.Reset()
				inArg = false
			}
		default:
			current.WriteRune(r)
			inArg = true
		}
	}
	if quote != 0 || escaped {
		return nil, errors.New("unterminated quote")
	}
	if inArg {
		args = append(args, current.String())
	}
	return args, nil
}
