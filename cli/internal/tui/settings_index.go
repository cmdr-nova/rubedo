package tui

import (
	"context"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

// A settings destination names a screen, not a daemon settings key.
type settingsDestination string

const (
	providersSettings  settingsDestination = "providers"
	toolSignIns        settingsDestination = "tool sign-ins"
	extensionsSettings settingsDestination = "manage extensions"
	extensionDirectory settingsDestination = "extensions"
	extensionFields    settingsDestination = "all settings"
	terminalDisplay    settingsDestination = "terminal display"
	chatDisplay        settingsDestination = "chat display"
)

type settingsIndex struct {
	listView

	panes       []settingsPane
	problem     string
	generation  int
	width       int
	inDirectory bool
}

type (
	openSettingsMsg  struct{}
	closeSettingsMsg struct{}
)

type refreshSettingsPanesMsg struct{}

type settingsPanesMsg struct {
	err   error
	panes []settingsPane
	gen   int
}

type settingsPane struct {
	screen                    tea.Msg
	owner, label, description string
	hasAccount, hasFields     bool
}

var servicePanes = map[string]settingsPane{
	"mcp":        {label: "MCP servers", description: "tool servers available to sessions", screen: ChatOpenCapabilityPageMsg{Kind: "mcp"}},
	"discord":    {label: "Discord", description: "connect Discord channels and direct messages to a session", screen: ChatOpenDiscordPageMsg{}},
	"webhooks":   {label: "webhooks", description: "wake sessions with signed events", screen: ChatOpenWebhooksPageMsg{}},
	"web-search": {label: "web search", description: "choose which services search and in what order", screen: ChatOpenPageMsg{Command: "/web-search"}},
}

func extensionPanes(inventory []daemon.GlobalExtension, sections []daemon.ExtensionSettingsSection, auth daemon.SignIns, hasSession bool) []settingsPane {
	declared := declaredSettingsByName(sections)
	byOwner := make(map[string]settingsPane)
	for _, item := range inventory {
		if pane, ok := inventoryExtensionPane(item, declared, hasSession); ok {
			byOwner[item.ID] = pane
		}
	}
	mergeServiceAccountPanes(byOwner, auth)
	panes := slices.Collect(maps.Values(byOwner))
	slices.SortFunc(panes, func(a, b settingsPane) int {
		if order := strings.Compare(strings.ToLower(a.label), strings.ToLower(b.label)); order != 0 {
			return order
		}
		return strings.Compare(a.owner, b.owner)
	})
	return panes
}

func declaredSettingsByName(sections []daemon.ExtensionSettingsSection) map[string]daemon.ExtensionSettingsSection {
	declared := make(map[string]daemon.ExtensionSettingsSection, len(sections))
	for _, section := range sections {
		declared[section.Name] = section
	}
	return declared
}

func inventoryExtensionPane(item daemon.GlobalExtension, declared map[string]daemon.ExtensionSettingsSection, hasSession bool) (settingsPane, bool) {
	if !item.Enabled || item.Quarantined {
		return settingsPane{}, false
	}
	pane, specialized := servicePanes[item.ID]
	if !specialized || !hasSession {
		section, ok := declared[item.ID]
		if !ok || len(section.Fields) == 0 {
			return settingsPane{}, false
		}
		pane = settingsPane{label: section.Label, description: section.Description}
	}
	pane.owner = item.ID
	pane.hasFields = len(declared[item.ID].Fields) > 0
	return pane, true
}

func mergeServiceAccountPanes(byOwner map[string]settingsPane, auth daemon.SignIns) {
	addAccount := func(id, label string) {
		pane, ok := byOwner[id]
		if !ok {
			pane = settingsPane{owner: id, label: label, description: "service account"}
		}
		pane.hasAccount = true
		byOwner[id] = pane
	}
	for _, login := range auth.Logins {
		if login.Kind == "service" {
			addAccount(login.Provider, providerName(login.Provider, login.Label))
		}
	}
	for _, account := range auth.Accounts {
		if account.Kind == "service" {
			addAccount(account.Provider, providerName(account.Provider, ""))
		}
	}
}

func newSettingsIndex(hasSession bool) settingsIndex {
	m := settingsIndex{listView: newListView("find a setting")}
	m.setDestinations(hasSession)
	return m
}

func (m *settingsIndex) setDestinations(hasSession bool) {
	var rows []listEntry
	addRow := func(section, key, label, description string, includes ...string) {
		rows = append(rows, listEntry{
			key: key, name: label,
			detail: func(int) []string { return []string{description} },
			search: append(slices.Clone(includes), section, description),
		})
	}
	add := func(section string, dest settingsDestination, description string, includes ...string) {
		addRow(section, string(dest), string(dest), description, includes...)
	}
	if !m.inDirectory {
		add("connections", providersSettings, "subscriptions, API keys and account rotation", "Claude", "ChatGPT", "Gemini", "API keys and endpoints")
		add("agent", extensionDirectory, "configure an extension or browse all settings")
		add("preferences", terminalDisplay, "appearance and behavior in this terminal", "model names", "session filter")
		add("preferences", chatDisplay, "sender labels shared across clients", "assistant name")
	}
	for _, pane := range m.panes {
		addRow("", "extension/"+pane.owner, pane.label, pane.description, pane.owner)
		rows[len(rows)-1].hidden = !m.inDirectory
	}
	if hasSession {
		add("", extensionsSettings, "choose which extensions are enabled", "daemon defaults", "session overrides")
		rows[len(rows)-1].hidden = !m.inDirectory
	}
	add("", extensionFields, "search every declared setting, including daemon settings")
	rows[len(rows)-1].hidden = !m.inDirectory
	m.setRows(rows)
}

func (m *settingsIndex) SetSize(width, height int) {
	m.width = width
	m.setSize(width, height)
}

func (m *settingsIndex) Update(msg tea.Msg) (settingsIndex, tea.Cmd) {
	if key, ok := msg.(tea.KeyPressMsg); ok {
		switch key.String() {
		case "esc", "ctrl+c":
			if m.inDirectory {
				return *m, func() tea.Msg { return extensionDirectory }
			}
			return *m, func() tea.Msg { return closeSettingsMsg{} }
		case "ctrl+r":
			return *m, func() tea.Msg { return refreshSettingsPanesMsg{} }
		case "enter":
			if row, ok := m.highlighted(); ok {
				return *m, func() tea.Msg { return settingsDestination(row.key) }
			}
			return *m, nil
		}
	}
	cmd := m.update(msg)
	return *m, cmd
}

func (m *settingsIndex) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *settingsIndex) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	footer := m.footer(render, m.width)
	title := "/settings"
	if m.inDirectory {
		title += " › extensions"
	}
	page := m.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(title), m.problem, footer)
	page.Detail = nil
	if row, ok := m.highlighted(); ok {
		page.Summary = row.detail(m.width)[0]
	}
	return page
}

func (m *Workspace) loadSettingsPanes() tea.Cmd {
	if m.Conn == nil {
		return nil
	}
	m.Settings.generation = nextPageGeneration()
	conn, gen, hasSession := m.Conn, m.Settings.generation, m.ActiveSession != nil
	return func() tea.Msg {
		inventory, err := daemon.GlobalExtensions(context.Background(), conn)
		if err != nil {
			return settingsPanesMsg{gen: gen, err: err}
		}
		fields, err := daemon.GetExtensionSettings(context.Background(), conn)
		if err != nil {
			return settingsPanesMsg{gen: gen, err: err}
		}
		auth, err := daemon.SignInList(context.Background(), conn)
		return settingsPanesMsg{gen: gen, panes: extensionPanes(inventory, fields.Sections, auth, hasSession), err: err}
	}
}

func (m *Workspace) openSettings() tea.Cmd {
	m.settingsReturn = m.State
	m.Settings = newSettingsIndex(m.ActiveSession != nil)
	m.Settings.SetSize(m.Width, m.Height)
	m.State = AppStateSettings
	m.settingsPath = []AppState{AppStateSettings}
	return m.loadSettingsPanes()
}

type openToolAccountMsg struct{ owner string }

func (m *Workspace) openToolAccount(owner string) tea.Cmd {
	cmd := m.openLogin("")
	m.Login.destination, m.Login.toolOwner = toolSignIns, owner
	m.Login.buildChoosePicker()
	return cmd
}

func (m *settingsIndex) paneFor(owner string) *settingsPane {
	for i := range m.panes {
		if m.panes[i].owner == owner {
			return &m.panes[i]
		}
	}
	return nil
}

func (m *Workspace) openSettingsDestination(dest settingsDestination) tea.Cmd {
	owner, isPane := strings.CutPrefix(string(dest), "extension/")
	fromPicker := m.State == AppStateExtensionPicker && m.ExtensionPicker.settings != nil && isPane
	if m.State != AppStateSettings && !fromPicker {
		return nil
	}
	switch dest {
	case providersSettings:
		cmd := m.openLogin("")
		m.Login.destination = dest
		m.Login.buildChoosePicker()
		return cmd
	case extensionDirectory:
		m.toggleExtensionDirectory()
		return nil
	case chatDisplay, terminalDisplay, extensionFields:
		cmd := m.openConfigPage()
		m.ConfigPage.destination = dest
		return cmd
	case extensionsSettings:
		_, cmd := m.Receive(ChatOpenExtensionPickerMsg{})
		return cmd
	case toolSignIns:
		return nil
	default:
		if !isPane {
			return nil
		}
		return m.openExtensionPane(owner)
	}
}

func (m *Workspace) toggleExtensionDirectory() {
	m.Settings.inDirectory = !m.Settings.inDirectory
	m.Settings.input.SetValue("")
	m.Settings.setDestinations(m.ActiveSession != nil)
	m.Settings.Cursor = 0
	if !m.Settings.inDirectory {
		m.Settings.refilter(string(extensionDirectory))
	}
}

func (m *Workspace) openExtensionPane(owner string) tea.Cmd {
	pane := m.Settings.paneFor(owner)
	if pane == nil {
		return nil
	}
	if pane.hasAccount && !pane.hasFields && pane.screen == nil {
		return m.openToolAccount(pane.owner)
	}
	if pane.hasFields || pane.hasAccount {
		cmd := m.openConfigPage()
		m.ConfigPage.destination = extensionFields
		m.ConfigPage.paneOwner, m.ConfigPage.paneLabel = pane.owner, pane.label
		m.ConfigPage.hasAccount, m.ConfigPage.serviceScreen = pane.hasAccount, pane.screen
		return cmd
	}
	_, cmd := m.Receive(pane.screen)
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

func (m *settingsIndex) footer(render chrome.FooterRenderer, width int) string {
	var hints []chrome.Hint
	if len(m.shown) > 0 {
		hints = append(hints, chrome.Hint{Key: chrome.VerticalKeys, Does: "select"}, chrome.Hint{Key: "enter", Does: "open"})
	}
	if m.problem != "" {
		hints = append(hints, chrome.Hint{Key: "ctrl+r", Does: "retry"})
	}
	return render(width, append(hints, chrome.Hint{Key: "esc", Does: "back"}), "", false)
}

func (m *settingsIndex) Keys(width int, render chrome.FooterRenderer) string {
	return m.footer(render, width)
}
