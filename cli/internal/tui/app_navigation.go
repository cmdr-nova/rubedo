package tui

import (
	"albedo/cli/internal/terminalclient"
	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

func (m *Workspace) initScreen() tea.Cmd {
	switch m.State {
	case AppStateChat:
		return tea.Batch(m.Chat.Init(), m.loadCommandCatalogCmd(m.CatalogGen), m.recordOpenCmd(m.ActiveSession.ID))
	case AppStateLogin:
		return m.Login.initWithProfiles(m.Profiles)
	case AppStateSessionPicker:
		return tea.Batch(m.SessionPicker.Init(), m.SessionPicker.PreviewCmd())
	case AppStateModelPicker, AppStateExtensionPicker, AppStateTreePicker, AppStateContextInspector,
		AppStatePageView, AppStateCapabilityPage, AppStateWebhooksPage, AppStateDiscordPage,
		AppStateConfigPage, AppStateAgents, AppStateFolderPicker, AppStateQuota,
		AppStateUsage, AppStateSettings, AppStatePersonaPicker, AppStatePersonasPage,
		terminalclient.RouteCount:
		return nil
	}
	return nil
}

func (m *Workspace) returnToChat() tea.Cmd {
	if m.Chat.SessionID != m.ActiveSession.ID {
		return tea.Batch(m.setChatSession(*m.ActiveSession, false), m.recordOpenCmd(m.ActiveSession.ID))
	}
	m.State = AppStateChat
	return nil
}

func (m *Workspace) openLogin(name string) tea.Cmd {
	previous := m.Login.Close()
	m.Login = NewLoginModel(m.Conn, name, m.openBrowser)
	return tea.Batch(previous, m.openScreen(AppStateLogin, &m.Login))
}

func (m *Workspace) openSessions() tea.Cmd {
	m.State = AppStateSessionPicker
	m.updateSessionPickerItems()
	m.SessionGen++
	return tea.Batch(m.SessionPicker.Init(), m.loadSessionsCmd(m.SessionGen), m.refreshSettingsCmd())
}

type screen interface {
	SetSize(int, int)
	Init() tea.Cmd
}

func (m *Workspace) openScreen(state AppState, s screen) tea.Cmd {
	s.SetSize(m.Width, m.Height)
	if n := len(m.settingsPath); n > 0 && m.settingsPath[n-1] == m.State {
		m.settingsPath = append(m.settingsPath, state)
	}
	m.State = state
	return s.Init()
}

func (m *Workspace) openModelPicker() tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	m.ModelPicker.Close()
	m.ModelPicker = NewModelPickerModel(m.Conn, m.Profiles, m.ActiveSession.Model, m.ActiveSession.Provider, m.ActiveSession.Effort)
	m.ModelPicker.SessionID, m.ModelPicker.CyberAccess = m.ActiveSession.ID, m.ActiveSession.CyberAccess
	return m.openScreen(AppStateModelPicker, &m.ModelPicker)
}

func (m *Workspace) openExtensionPicker() tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	m.ExtensionPicker = NewExtensionPickerModel(m.Conn, m.ActiveSession.ID)
	if m.State == AppStateSettings {
		m.ExtensionPicker.settings = &m.Settings
	}
	return m.openScreen(AppStateExtensionPicker, &m.ExtensionPicker)
}

// openConfigPage opens the extension settings screen, which is not scoped to
// a session.
func (m *Workspace) openConfigPage() tea.Cmd {
	m.ConfigPage = NewConfigPageModel(m.Conn)
	return m.openScreen(AppStateConfigPage, &m.ConfigPage)
}

// openPersonasPage uses the active workspace, while each row keeps its actual
// catalog scope (including global fallback). It does not change session intent.
func (m *Workspace) openPersonasPage() tea.Cmd {
	if m.State == AppStatePersonasPage {
		return nil
	}
	workspace := m.Workspace
	if m.ActiveSession != nil {
		workspace = m.ActiveSession.Workspace
	}
	m.personasPageReturn = m.State
	m.PersonasPage = NewPersonasPageModel(m.Conn, workspace)
	m.PersonasPage.Graphemes = m.Graphemes
	return m.openScreen(AppStatePersonasPage, &m.PersonasPage)
}

func (m *Workspace) openTreePicker(forkOnly bool) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	m.TreePicker = NewTreePickerModel(m.Conn, m.ActiveSession.ID)
	if forkOnly {
		m.TreePicker = NewForkPickerModel(m.Conn, m.ActiveSession.ID)
	}
	return m.openScreen(AppStateTreePicker, &m.TreePicker)
}

func (m *Workspace) openQuota() tea.Cmd {
	m.Quota = NewQuotaModel(m.Conn)
	return m.openScreen(AppStateQuota, &m.Quota)
}

// openUsage opens the usage screen, which is not scoped to a session.
func (m *Workspace) openUsage() tea.Cmd {
	m.Usage = NewUsageModel(m.Conn)
	return m.openScreen(AppStateUsage, &m.Usage)
}

func (m *Workspace) openContextInspector() tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	m.ContextInspector = NewContextInspectorModel(m.Conn, m.ActiveSession.ID)
	return m.openScreen(AppStateContextInspector, &m.ContextInspector)
}

// openFolderPicker offers the session another folder; a retry is the turn
// its missing folder refused.
func (m *Workspace) openFolderPicker(retry *WorkspaceRetry) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	m.FolderPicker.Close()
	m.FolderPicker = NewFolderPicker(daemonFolders{conn: m.Conn, condition: m.sessionCondition}, *m.ActiveSession, retry)
	m.FolderPicker.Tick = m.Tick
	m.folderReturn = AppStateChat
	return m.openScreen(AppStateFolderPicker, &m.FolderPicker)
}

// openFolderBrowser lists sessions by folder, from the sessions view.
func (m *Workspace) openFolderBrowser(query string) tea.Cmd {
	m.FolderPicker.Close()
	m.FolderPicker = NewFolderBrowser(daemonFolders{conn: m.Conn}, m.Workspace, query)
	m.FolderPicker.Tick = m.Tick
	m.folderReturn = AppStateSessionPicker
	return m.openScreen(AppStateFolderPicker, &m.FolderPicker)
}

// moved takes the daemon's answer to moving the session on screen.
func (m *Workspace) moved(msg FolderMovedMsg) tea.Cmd {
	if m.ActiveSession == nil || msg.SessionID != m.ActiveSession.ID {
		return nil
	}
	if msg.Err != nil {
		if m.State == AppStateFolderPicker {
			m.FolderPicker.Refused(msg.Err)
		} else {
			m.AddError(chrome.OperationError(msg.Err, "Could not move this session: ", "The session may have moved. Check its folder before trying again."))
		}
		return m.refusedConfigurationCmd(msg.Err)
	}
	if msg.Session != nil && msg.Session.ETag != "" {
		captured := *msg.Session
		m.ActiveSession = &captured
	}
	m.ActiveSession.Workspace, m.ActiveSession.Location, m.Workspace = msg.Workspace, msg.Location, msg.Workspace
	m.updateSession(*m.ActiveSession)
	m.State = AppStateChat
	return m.Chat.Moved(*m.ActiveSession, msg.Retry)
}

// Close releases this application's reads and subscriptions. Shared daemon
// work and admitted mutations continue independently of the terminal.
func (m *Workspace) Close() tea.Cmd {
	m.Chat.Close()
	m.Agents.Close()
	m.ModelPicker.Close()
	m.FolderPicker.Close()
	cleanup := m.Login.Close()
	attached := m.attachedTo
	if attached == nil {
		return cleanup
	}
	// the caller runs one command, so the attached view's cleanup and the
	// forward's teardown run inside it
	m.attachedTo = nil
	inner := attached.app.Close()
	return func() tea.Msg {
		for _, c := range []tea.Cmd{inner, cleanup} {
			if c != nil {
				c()
			}
		}
		attached.attachment.Close()
		return nil
	}
}
