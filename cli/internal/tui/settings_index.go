package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chrome"
	"slices"

	tea "charm.land/bubbletea/v2"
)

// A settings destination names a screen, not a daemon settings key.
type settingsDestination string

const (
	providersSettings  settingsDestination = "providers"
	toolSignIns        settingsDestination = "tool sign-ins"
	mcpServers         settingsDestination = "MCP servers"
	discordSettings    settingsDestination = "Discord"
	webhooksSettings   settingsDestination = "webhooks"
	extensionsSettings settingsDestination = "extensions"
	extensionFields    settingsDestination = "extension settings"
	webSearchSettings  settingsDestination = "web search"
	terminalDisplay    settingsDestination = "terminal display"
	chatDisplay        settingsDestination = "chat display"
)

type settingsIndex struct {
	listView
	width int
}

type openSettingsMsg struct{}
type closeSettingsMsg struct{}

func newSettingsIndex(signIns []daemon.SignIn, hasSession bool) settingsIndex {
	m := settingsIndex{listView: newListView("find a setting")}
	m.sectionTitle = func(title string, width int) string { return accountsRule(title, -1, "", width) }
	m.setDestinations(signIns, hasSession)
	return m
}

func (m *settingsIndex) setDestinations(signIns []daemon.SignIn, hasSession bool) {
	var tools []string
	for _, login := range signIns {
		if login.Kind == "service" {
			tools = append(tools, toolName(login))
		}
	}
	slices.Sort(tools)
	var rows []listEntry
	add := func(section string, dest settingsDestination, description string, includes ...string) {
		rows = append(rows, listEntry{
			key: string(dest), section: section, name: string(dest),
			search: append(slices.Clone(includes), section, description),
			detail: func(width int) []string {
				lines := paneTitle(string(dest), description, width)
				for _, example := range includes {
					lines = append(lines, paneNote(example, width)...)
				}
				return lines
			},
		})
	}
	add("connections", providersSettings, "subscriptions, API keys and account rotation", "Claude", "ChatGPT", "Gemini", "API keys and endpoints")
	add("connections", toolSignIns, "accounts used by extensions", tools...)
	if hasSession {
		add("connections", mcpServers, "tool servers available to sessions", "configured servers", "server sign-ins")
		add("connections", discordSettings, "bots and channels available to sessions", "bots", "allowed channels")
		add("connections", webhooksSettings, "external services that can wake a session", "endpoints", "session access")
		add("agent", extensionsSettings, "choose which extensions are enabled", "daemon defaults", "session overrides")
	}
	add("agent", extensionFields, "settings declared by the daemon and its extensions", "context", "agent limits", "tools")
	if hasSession {
		add("agent", webSearchSettings, "choose which services search and in what order", "search order", "available services")
	}
	add("preferences", terminalDisplay, "appearance and behavior in this terminal", "model names", "session filter")
	add("preferences", chatDisplay, "sender labels shared across clients", "assistant name")
	m.setRows(rows)
}

func (m *settingsIndex) SetSize(width, height int) {
	m.width = width
	m.setSize(width, height)
}

func (m settingsIndex) Update(msg tea.Msg) (settingsIndex, tea.Cmd) {
	if key, ok := msg.(tea.KeyPressMsg); ok {
		switch key.String() {
		case "esc", "ctrl+c":
			return m, func() tea.Msg { return closeSettingsMsg{} }
		case "enter":
			if row, ok := m.highlighted(); ok {
				return m, func() tea.Msg { return settingsDestination(row.key) }
			}
			return m, nil
		}
	}
	cmd := m.update(msg)
	return m, cmd
}

func (m settingsIndex) Page() terminalui.Page {
	var hints []chrome.Hint
	if len(m.shown) > 0 {
		hints = append(hints, chrome.Hint{Key: "↑↓", Does: "move"}, chrome.Hint{Key: "enter", Does: "open"})
	}
	footer := chrome.FooterLine(m.width, append(hints, chrome.Hint{Key: "esc", Does: "back"}), "", false)
	return m.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/settings"), "", footer)
}

func (m *Workspace) openSettings() {
	m.settingsReturn = m.State
	m.Settings = newSettingsIndex(m.signIns, m.ActiveSession != nil)
	m.Settings.SetSize(m.Width, m.Height)
	m.State = AppStateSettings
	m.settingsPath = []AppState{AppStateSettings}
}

func (m *Workspace) openSettingsDestination(dest settingsDestination) tea.Cmd {
	if m.State != AppStateSettings {
		return nil
	}
	var msg tea.Msg
	switch dest {
	case providersSettings, toolSignIns:
		cmd := m.openLogin("")
		m.Login.destination = dest
		m.Login.buildChoosePicker()
		return cmd
	case chatDisplay, terminalDisplay, extensionFields:
		cmd := m.openConfigPage()
		m.ConfigPage.destination = dest
		return cmd
	case extensionsSettings:
		msg = ChatOpenExtensionPickerMsg{}
	case mcpServers:
		msg = ChatOpenCapabilityPageMsg{Kind: "mcp"}
	case discordSettings:
		msg = ChatOpenDiscordPageMsg{}
	case webhooksSettings:
		msg = ChatOpenWebhooksPageMsg{}
	case webSearchSettings:
		msg = ChatOpenPageMsg{Command: "/web-search"}
	default:
		return nil
	}
	_, cmd := m.Receive(msg)
	return cmd
}

// Keep the index and its child screens mounted. Nested destinations such as
// extensions → Discord return to the picker that opened them.
func (m *Workspace) restoreSettings() bool {
	n := len(m.settingsPath)
	if n < 2 || m.settingsPath[n-1] != m.State {
		return false
	}
	m.State = m.settingsPath[n-2]
	m.settingsPath = m.settingsPath[:n-1]
	return true
}
