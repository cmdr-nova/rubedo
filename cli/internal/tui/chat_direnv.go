package tui

import (
	"context"
	"strings"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// ChatDirenvMsg answers a read of the session folder's .envrc, or a choice
// for it (Chose names the choice; empty for a read).
type ChatDirenvMsg struct {
	Err        error
	SessionID  string
	Workspace  string
	Chose      string
	Folder     daemon.DirenvFolder
	Generation int64
}

// direnvCmd reads whether the folder's .envrc waits for a choice: when the
// chat opens and after a move. A daemon without the direnv extension, or any
// failure, leaves the question away.
func (m ChatModel) direnvCmd() tea.Cmd {
	if m.client == nil || m.Workspace == "" {
		return nil
	}
	client, ctx, id, generation, workspace := m.client, m.streamCtx, m.SessionID, m.Generation, m.Workspace
	return func() tea.Msg {
		folder, err := client.Direnv(ctx, workspace)
		return ChatDirenvMsg{SessionID: id, Generation: generation, Workspace: workspace, Folder: folder, Err: err}
	}
}

// answerDirenv handles a key while the question is open over an empty
// composer: y loads the .envrc, n ignores it, esc puts the question away
// until the chat opens again. Other typing is held back, so the first letter
// of a prompt never answers by accident; keys that type nothing pass on.
func (m *ChatModel) answerDirenv(msg tea.KeyPressMsg) (tea.Cmd, bool) {
	switch {
	case msg.String() == "esc":
		m.direnvAsk = nil
		m.syncLayout()
		return nil, true
	case strings.EqualFold(msg.Text, "y"):
		return m.chooseDirenv("load"), true
	case strings.EqualFold(msg.Text, "n"):
		return m.chooseDirenv("ignore"), true
	case msg.Text != "":
		return nil, true
	}
	return nil, false
}

func (m *ChatModel) chooseDirenv(choice string) tea.Cmd {
	m.direnvAsk = nil
	m.syncLayout()
	client, id, generation, workspace := m.client, m.SessionID, m.Generation, m.Workspace
	return func() tea.Msg {
		folder, err := client.ChooseDirenv(context.Background(), workspace, choice)
		return ChatDirenvMsg{SessionID: id, Generation: generation, Workspace: workspace, Chose: choice, Folder: folder, Err: err}
	}
}

func (m *ChatModel) direnvAnswered(msg ChatDirenvMsg) tea.Cmd {
	if msg.SessionID != m.SessionID || msg.Generation != m.Generation || msg.Workspace != m.Workspace {
		return nil
	}
	if msg.Chose == "" {
		if msg.Err == nil && (msg.Folder.Ask || m.direnvAsk != nil) {
			m.direnvAsk = nil
			if msg.Folder.Ask {
				m.direnvAsk = &msg.Folder
			}
			m.syncLayout()
		}
		return nil
	}
	if msg.Err != nil {
		m.Notices.Add("could not "+msg.Chose+" .envrc: "+msg.Err.Error()+" · /direnv to try again", true)
		m.syncLayout()
		return nil
	}
	m.CopyStatus = "jobs here start without .envrc · /direnv to change"
	if msg.Chose == "load" {
		m.CopyStatus = "jobs here now load " + msg.Folder.Envrc
	}
	m.copyStatusRevision++
	return m.clearCopyStatusCmd()
}

// direnvRows is the question above the composer: one row, or two when the
// keys do not fit beside it.
func (m ChatModel) direnvRows(width int) []string {
	if m.direnvAsk == nil {
		return nil
	}
	question := "this folder has a .envrc · load it into run() jobs here?"
	if m.direnvAsk.Choice == "load" {
		question = ".envrc changed since you allowed it · load the new one?"
	}
	keys := keyHints(hint{"y", "load"}, hint{"n", "ignore"}, hint{"esc", "later"})
	if ansi.StringWidth(question)+3+ansi.StringWidth(keys) <= width {
		return []string{DefaultStyles.Warning.Render(question) + "   " + keys}
	}
	return []string{
		DefaultStyles.Warning.Render(ansi.Truncate(question, width, "…")),
		ansi.Truncate(keys, width, "…"),
	}
}
