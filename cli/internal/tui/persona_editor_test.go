package tui

import (
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/property"
)

// This subprocess is an editor that saves text, and may then fail. Running the
// process is the seam here: a synthetic completion cannot catch lost file bytes.
func TestPersonaEditorHelper(t *testing.T) {
	if os.Getenv("ALBEDO_PERSONA_EDITOR_HELPER") != "1" {
		return
	}
	data, err := base64.StdEncoding.DecodeString(os.Getenv("ALBEDO_PERSONA_EDITOR_TEXT"))
	if err == nil {
		//nolint:gosec // G703: test helper writes to the temporary path passed by the test harness.
		err = os.WriteFile(os.Args[len(os.Args)-1], data, 0o600)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if os.Getenv("ALBEDO_PERSONA_EDITOR_FAIL") == "1" {
		os.Exit(7)
	}
	os.Exit(0)
}

func TestPersonaEditorRetainsSavedWorkEvenWhenEditorFails(t *testing.T) {
	ctx := t.Context()
	property.Check(t, func(t *rapid.T) {
		text := rapid.StringMatching(`[a-zA-Z0-9 \n]{0,100}`).Draw(t, "saved text")
		fail := rapid.Bool().Draw(t, "editor exits unsuccessfully")
		//nolint:gosec // G204: re-execs the current test binary to run TestPersonaEditorHelper.
		command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestPersonaEditorHelper$")
		failFlag := "0"
		if fail {
			failFlag = "1"
		}
		command.Env = append(os.Environ(), "ALBEDO_PERSONA_EDITOR_HELPER=1", "ALBEDO_PERSONA_EDITOR_FAIL="+failFlag, "ALBEDO_PERSONA_EDITOR_TEXT="+base64.StdEncoding.EncodeToString([]byte(text)))
		p := &personaEditorProcess{Cmd: command, text: "original"}
		p.SetStdout(io.Discard)
		p.SetStderr(io.Discard)
		err := p.Run()
		defer removePersonaDraft(p.path)
		if fail != (err != nil) || !p.read || p.text != text {
			t.Fatalf("lost editor result: error=%v read=%v text=%q", err, p.read, p.text)
		}
		saved, readErr := os.ReadFile(p.path)
		if readErr != nil || string(saved) != text {
			t.Fatal("recovery file disappeared or lost the saved edit")
		}
		directory, statErr := os.Stat(filepath.Dir(p.path))
		if statErr != nil || directory.Mode().Perm() != 0o700 {
			t.Fatal("recovery directory is not private")
		}
	})
}

func TestPersonaEditorNoChangeOnlyDeletesItsOwnDraft(t *testing.T) {
	base := t.TempDir()
	property.Check(t, func(t *rapid.T) {
		m := personaDraftShot(100, 24)
		text := rapid.StringMatching(`[a-z ]{1,100}`).Draw(t, "unchanged document")
		directory, err := os.MkdirTemp(base, "draft-")
		if err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(directory, "reviewer.md")
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		m.Opening, m.Draft.Original, m.Draft.Text = true, text, text
		m, cmd := m.Update(personaEditorFinishedMsg{Gen: m.Generation, Text: text, Read: true, Path: path})
		if m.Draft != nil || cmd == nil || !strings.Contains(m.Notice, "No changes") {
			t.Fatal("unchanged edit stayed pending")
		}
		cmd()
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatal("unchanged edit left a recovery file")
		}
	})
}
