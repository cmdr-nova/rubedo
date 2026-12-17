package tui

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func parseShellInput(input string) (string, bool) {
	if !strings.HasPrefix(input, "!") {
		return "", false
	}
	return strings.TrimSpace(strings.TrimPrefix(input, "!")), true
}

func (m *ChatModel) startShellCommand(input string, cmds *[]tea.Cmd) {
	command, recognized := parseShellInput(input)
	if !recognized {
		return
	}
	if m.shellSubmitting {
		m.TextArea.SetValue(input)
		m.AddError("A shell command is still starting.")
		return
	}
	if command == "" {
		m.TextArea.SetValue(input)
		m.AddError("Type a shell command after !.")
		return
	}
	if m.Host != "" {
		m.TextArea.SetValue(input)
		m.AddError("! shell commands are unavailable for remote workspaces. No local command was run.")
		return
	}
	for _, entry := range m.History.Entries() {
		if entry.Kind == EntryShell && entry.ShellCommand != nil && entry.ShellCommand.Status == "running" {
			m.TextArea.SetValue(input)
			m.AddError("A shell command is already running. Cancel it or wait for it to finish.")
			return
		}
	}
	if m.shellIDsByCommand == nil {
		m.shellIDsByCommand = map[string]string{}
	}
	id := m.shellIDsByCommand[command]
	if id == "" {
		var err error
		id, err = daemon.NewShellCommandID()
		if err != nil {
			m.TextArea.SetValue(input)
			m.AddError(err.Error())
			return
		}
		m.shellIDsByCommand[command] = id
	}
	m.ClearNotices()
	m.shellSubmitting = true
	*cmds = append(*cmds, m.shellSubmitCmd(id, command, input))
	m.AddNotice("starting shell command…")
	m.syncLayout()
}

func (m *ChatModel) shellSubmitCmd(id, command, original string) tea.Cmd {
	session, generation, client := m.SessionID, m.Generation, m.client
	return func() tea.Msg {
		result, err := client.PutShellCommand(context.Background(), id, command)
		if err != nil {
			// A lost response is ambiguous. Query the same id before presenting a
			// retry; if that too fails, the retained ID makes a later retry safe.
			if recovered, readErr := client.GetShellCommand(context.Background(), id); readErr == nil && recovered.Command == command {
				result, err = recovered, nil
			}
		}
		return ChatShellSubmitMsg{Err: err, Command: result, SessionID: session, OriginalInput: original, Generation: generation}
	}
}

func shellEntry(command daemon.ShellCommand) HistoryEntry {
	seq := int64(0)
	if command.HistorySeq != nil {
		seq = *command.HistorySeq
	}
	return HistoryEntry{ID: command.ID, Kind: EntryShell, ShellCommand: &command, Seq: seq}
}

func (m *ChatModel) upsertShellCommand(command daemon.ShellCommand) {
	entry := shellEntry(command)
	if at := m.History.Find(command.ID); at >= 0 {
		old := m.History.Entries()[at]
		if old.ShellCommand != nil {
			previous := old.ShellCommand
			if previous.Status != "running" && command.Status == "running" {
				command.Status = previous.Status
				command.ExitCode, command.Error = previous.ExitCode, previous.Error
				command.Output, command.OutputBytes, command.Truncated = previous.Output, previous.OutputBytes, previous.Truncated
			}
			if previous.Delivery == "delivered" && command.Delivery != "delivered" {
				command.Delivery = "delivered"
			}
		}
		entry = shellEntry(command)
		entry.ShellOutputLoaded = old.ShellOutputLoaded
		entry.ShellExpandedOutput = old.ShellExpandedOutput
		if entry.ShellOutputLoaded && command.OutputBytes > int64(len(entry.ShellExpandedOutput)) {
			entry.ShellOutputLoaded, entry.ShellExpandedOutput = false, ""
		}
		m.History.Replace(entry)
	} else {
		m.History.Append(entry)
	}
	m.burstEpoch++ // The shell card may change without changing its history ID.
	m.rebuildSettledLines()
	m.refreshViewportContent()
}

func (m *ChatModel) cancelShellCommand(id string) tea.Cmd {
	for _, entry := range m.History.Entries() {
		if entry.Kind == EntryShell && entry.ShellCommand != nil && entry.ShellCommand.ID == id && entry.ShellCommand.Status == "running" {
			session, generation, client := m.SessionID, m.Generation, m.client
			return func() tea.Msg {
				command, err := client.StopShellCommand(context.Background(), id)
				return ChatShellCancelMsg{Err: err, Command: command, SessionID: session, Generation: generation}
			}
		}
	}
	return nil
}

func (m *ChatModel) shellOutputCmd(id string) tea.Cmd {
	if m.shellOutputOwner != id || m.shellOutputLoading {
		return nil
	}
	target := m.shellOutputTargetBytes(id)
	if target <= 0 {
		return nil
	}
	m.shellOutputLoading = true
	m.shellOutputRequest++
	request := m.shellOutputRequest
	session, generation, client := m.SessionID, m.Generation, m.client
	return func() tea.Msg {
		text, err := fetchShellOutput(client, id, target)
		return ChatShellOutputMsg{Err: err, ID: id, Text: text, SessionID: session, Generation: generation, Request: request}
	}
}

func (m *ChatModel) shellOutputTargetBytes(id string) int64 {
	for _, entry := range m.History.Entries() {
		if entry.ID == id && entry.ShellCommand != nil {
			return entry.ShellCommand.OutputBytes
		}
	}
	return 0
}

// A request belongs to one expansion. Reopening even the same command
// starts a new request, so a late reply cannot populate a closed card.
func (m *ChatModel) selectShellOutput(id string) {
	if m.shellOutputOwner == id {
		return
	}
	if at := m.History.Find(m.shellOutputOwner); at >= 0 {
		old := m.History.Entries()[at]
		if m.Renderer.Open != nil {
			m.Renderer.Open[entryKey(old)] = false
		}
		old.ShellOutputLoaded, old.ShellExpandedOutput = false, ""
		m.History.Replace(old)
		m.rebuildSettledLines()
		m.refreshViewportContent()
	}
	m.shellOutputOwner = id
	m.shellOutputLoading = false
}

func fetchShellOutput(client *daemon.ChatClient, id string, target int64) (string, error) {
	var output strings.Builder
	offset := int64(0)
	for offset < target {
		page, err := client.GetShellCommandOutput(context.Background(), id, offset, 65536)
		if err != nil {
			return "", err
		}
		output.WriteString(page.Text)
		offset += int64(len(page.Text))
		if page.NextOffset == nil || *page.NextOffset <= offset-int64(len(page.Text)) {
			break
		}
		if *page.NextOffset != offset {
			return "", errors.New("could not load the full shell output")
		}
	}
	if offset != target {
		return "", errors.New("could not load the full shell output")
	}
	return output.String(), nil
}

func (m *ChatModel) expandShellEntry(entry HistoryEntry) tea.Cmd {
	if entry.ShellCommand == nil {
		return nil
	}
	m.selectShellOutput(entry.ID)
	if entry.ShellOutputLoaded {
		return nil
	}
	if entry.ShellCommand.OutputBytes <= int64(len(entry.ShellCommand.Output)) {
		entry.ShellOutputLoaded, entry.ShellExpandedOutput = true, entry.ShellCommand.Output
		m.History.Replace(entry)
		m.rebuildSettledLines()
		m.refreshViewportContent()
		return nil
	}
	return m.shellOutputCmd(entry.ShellCommand.ID)
}

func (m *ChatModel) collapseShellEntry(entry HistoryEntry) {
	if m.shellOutputOwner == entry.ID {
		m.selectShellOutput("")
	}
}

func (m *ChatModel) toggleLatestShell() tea.Cmd {
	entries := m.History.Entries()
	for _, entry := range slices.Backward(entries) {
		if entry.Kind != EntryShell || entry.ShellCommand == nil {
			continue
		}
		key := entryKey(entry)
		if m.Renderer.Open == nil {
			m.Renderer.Open = map[string]bool{}
		}
		m.Renderer.Open[key] = !m.Renderer.Open[key]
		if m.Renderer.Open[key] {
			return m.expandShellEntry(entry)
		}
		m.collapseShellEntry(entry)
		return nil
	}
	return nil
}

func (m *ChatModel) handleShellResult(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case ChatShellSubmitMsg:
		m.handleShellSubmitMsg(msg)
		return nil, true
	case ChatShellCancelMsg:
		m.handleShellCancelMsg(msg)
		return nil, true
	case ChatShellOutputMsg:
		return m.handleShellOutputMsg(msg), true
	}
	return nil, false
}

func (m *ChatModel) handleShellSubmitMsg(msg ChatShellSubmitMsg) {
	if !m.isCurrentSession(msg.SessionID, msg.Generation) {
		return
	}
	m.shellSubmitting = false
	if msg.Err != nil {
		m.TextArea.SetValue(msg.OriginalInput)
		m.syncLayout()
		m.AddError(fmt.Sprintf("shell command was not confirmed: %v", msg.Err))
		return
	}
	delete(m.shellIDsByCommand, msg.Command.Command)
	m.upsertShellCommand(msg.Command)
}

func (m *ChatModel) handleShellCancelMsg(msg ChatShellCancelMsg) {
	if !m.isCurrentSession(msg.SessionID, msg.Generation) {
		return
	}
	if msg.Err != nil {
		m.AddError(msg.Err.Error())
		return
	}
	m.upsertShellCommand(msg.Command)
}

func (m *ChatModel) handleShellOutputMsg(msg ChatShellOutputMsg) tea.Cmd {
	if !m.isCurrentSession(msg.SessionID, msg.Generation) {
		return nil
	}
	if m.shellOutputOwner != msg.ID || !m.shellOutputLoading || m.shellOutputRequest != msg.Request {
		return nil
	}
	m.shellOutputLoading = false
	if msg.Err != nil {
		m.AddError(msg.Err.Error())
		return nil
	}
	at := m.History.Find(msg.ID)
	if at < 0 {
		return nil
	}
	entry := m.History.Entries()[at]
	if entry.ShellCommand == nil {
		return nil
	}
	if entry.ShellCommand.OutputBytes > int64(len(msg.Text)) {
		return m.shellOutputCmd(msg.ID)
	}
	entry.ShellExpandedOutput, entry.ShellOutputLoaded = msg.Text, true
	m.History.Replace(entry)
	m.rebuildSettledLines()
	m.refreshViewportContent()
	return nil
}
