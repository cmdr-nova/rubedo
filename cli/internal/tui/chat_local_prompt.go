package tui

import (
	"albedo/cli/internal/tui/localprompt"

	tea "charm.land/bubbletea/v2"
)

func (m *ChatModel) promptContext() localprompt.Context {
	return localprompt.Context{
		SessionID: m.SessionID, Generation: m.Generation, Workspace: m.Workspace,
		Local: m.client != nil && m.client.LocalDaemon(),
	}
}

func (m *ChatModel) syncLocalPrompt(selected func(string) bool) tea.Cmd {
	pending := m.localPrompt.Pending()
	cmd := m.localPrompt.Sync(m.promptContext(), selected)
	if pending != m.localPrompt.Pending() {
		m.syncLayout()
	}
	return cmd
}

func (m *ChatModel) promptAnswered(msg localprompt.Result) tea.Cmd {
	status, err := m.localPrompt.Update(m.promptContext(), msg)
	if err != nil {
		m.Notices.Add(err.Error(), true)
	}
	if status != "" {
		m.CopyStatus = status
		m.copyStatusRevision++
		return m.clearCopyStatusCmd()
	}
	m.syncLayout()
	return nil
}
