package tui

import (
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func direnvAskingChat(t *testing.T) ChatModel {
	t.Helper()
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj"}
	m := newTestChatModel(t, session)
	m.SetSize(100, 30)
	m, _ = m.Update(ChatDirenvMsg{SessionID: "s", Generation: m.Generation, Workspace: session.Workspace, Folder: daemon.DirenvFolder{Workspace: session.Workspace, Envrc: "/Users/dawn/proj/.envrc", Ask: true}})
	if m.direnvAsk == nil {
		t.Fatal("a folder that asks did not open the question")
	}
	return m
}

func letter(r rune) tea.KeyPressMsg { return tea.KeyPressMsg{Code: r, Text: string(r)} }

// The question answers to one letter, so a prompt typed before reading it must
// not answer it with its first letter or lose that letter into the composer.
func TestDirenvQuestionHoldsTypingUntilAnswered(t *testing.T) {
	m := direnvAskingChat(t)
	m, _ = m.Update(letter('h'))
	if m.direnvAsk == nil || m.TextArea.Value() != "" {
		t.Fatalf("another letter answered or typed: asking=%v composer=%q", m.direnvAsk != nil, m.TextArea.Value())
	}
	m, cmd := m.Update(letter('y'))
	if m.direnvAsk != nil || cmd == nil {
		t.Fatal("y did not answer the question")
	}

	m = direnvAskingChat(t)
	m.TextArea.SetValue("draft ")
	m, _ = m.Update(letter('n'))
	if m.direnvAsk == nil || m.TextArea.Value() != "draft n" {
		t.Fatalf("n over a draft answered instead of typing: composer=%q", m.TextArea.Value())
	}

	m = direnvAskingChat(t)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.direnvAsk != nil {
		t.Fatal("esc left the question open")
	}
}
