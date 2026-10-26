package tui

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func direnvAskingChat(t *testing.T) ChatModel {
	t.Helper()
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj"}
	m := newTestChatModel(t, session)
	m.SetSize(100, 30)
	m, _ = m.Update(ChatDirenvMsg{SessionID: "s", Generation: m.Generation, Workspace: session.Workspace, Envrc: "/Users/dawn/proj/.envrc"})
	if m.direnvAsk == "" {
		t.Fatal("a blocked .envrc did not open the question")
	}
	return m
}

func letter(r rune) tea.KeyPressMsg { return tea.KeyPressMsg{Code: r, Text: string(r)} }

// The question answers to one letter, so a prompt typed before reading it must
// not answer it with its first letter or lose that letter into the composer.
func TestDirenvQuestionHoldsTypingUntilAnswered(t *testing.T) {
	m := direnvAskingChat(t)
	m, _ = m.Update(letter('h'))
	if m.direnvAsk == "" || m.TextArea.Value() != "" {
		t.Fatalf("another letter answered or typed: asking=%q composer=%q", m.direnvAsk, m.TextArea.Value())
	}
	m, cmd := m.Update(letter('y'))
	if m.direnvAsk != "" || cmd == nil {
		t.Fatal("y did not answer the question")
	}

	m = direnvAskingChat(t)
	m.TextArea.SetValue("draft ")
	m, _ = m.Update(letter('n'))
	if m.direnvAsk == "" || m.TextArea.Value() != "draft n" {
		t.Fatalf("n over a draft answered instead of typing: composer=%q", m.TextArea.Value())
	}

	m = direnvAskingChat(t)
	m, cmd = m.Update(letter('n'))
	if m.direnvAsk != "" || cmd != nil {
		t.Fatal("n did not put the question away on its own")
	}
}

// blockedEnvrc reads direnv's own JSON, so it runs the real direnv: a new
// .envrc asks, an allowed one does not.
func TestBlockedEnvrcAsksUntilDirenvAllowsIt(t *testing.T) {
	if _, err := exec.LookPath("direnv"); err != nil {
		t.Skip("needs direnv")
	}
	home := t.TempDir()
	for _, name := range []string{"XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"} {
		t.Setenv(name, filepath.Join(home, name))
	}
	dir := t.TempDir()
	envrc := filepath.Join(dir, ".envrc")
	if err := os.WriteFile(envrc, []byte("export A=1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	found, err := blockedEnvrc(dir)
	if err != nil || filepath.Base(found) != ".envrc" {
		t.Fatalf("a new .envrc is not blocked: %q %v", found, err)
	}
	if out, err := exec.Command("direnv", "allow", found).CombinedOutput(); err != nil {
		t.Fatalf("direnv allow: %v %s", err, out)
	}
	if found, err := blockedEnvrc(dir); err != nil || found != "" {
		t.Fatalf("an allowed .envrc still asks: %q %v", found, err)
	}
}
