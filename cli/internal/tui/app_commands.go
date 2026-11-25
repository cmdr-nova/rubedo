package tui

import (
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

func (m *Workspace) handleCommandResults(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case modelChangedMsg:
		if msg.Gen != m.ModelGen || m.ActiveSession == nil || msg.SessionID != m.ActiveSession.ID {
			return nil, true
		}
		if msg.Selection != nil {
			selected := msg.Selection
			m.ActiveSession.Model, m.Chat.Model = selected.Model, selected.Model
			m.ActiveSession.CyberAccess, m.Chat.CyberAccess = selected.CyberAccess, selected.CyberAccess
			m.ActiveSession.Effort, m.Chat.Effort = selected.Effort, selected.Effort
			m.ActiveSession.Provider, m.Chat.Provider = selected.Provider, selected.Provider
			m.ActiveSession.Protocol = selected.Protocol
			m.ActiveSession.ETag = selected.ETag
			m.updateSession(*m.ActiveSession)
			if selected.DefaultETag != "" {
				m.Profiles.ETag = selected.DefaultETag
				profile := m.Profiles.Providers[selected.Provider]
				profile.Model = selected.Model
				if selected.Effort != "inherit" {
					profile.Effort = nil
					if selected.Effort != "" {
						profile.Effort = new(selected.Effort)
					}
				}
				if m.Profiles.Providers != nil {
					m.Profiles.Providers[selected.Provider] = profile
				}
			}
			m.ModelPicker.Saving = false
			if m.State == AppStateModelPicker {
				m.State = AppStateChat
			}
			m.ClearNotices()
		}
		if msg.Err != nil {
			message := chrome.OperationError(msg.Err, "Model settings error: ", "Model settings may have changed. Check them before trying again.")
			if refusedConfiguration(msg.Err) {
				message += " Re-read the settings; try again."
			}
			if m.State == AppStateModelPicker {
				m.ModelPicker.Saving = false
				m.ModelPicker.Error = message
			} else {
				m.AddError(message)
			}
			return m.refusedConfigurationCmd(msg.Err), true
		}
		if msg.Selection != nil {
			return m.Chat.modelNameCmd(), true
		}
		return nil, true
	case commandExecutedMsg:
		if msg.Gen != m.CommandGen || (msg.SessionID != "" && (m.ActiveSession == nil || msg.SessionID != m.ActiveSession.ID)) {
			return nil, true
		}
		if msg.ModelsETag != "" {
			if m.SettingsETags == nil {
				m.SettingsETags = map[string]string{}
			}
			m.SettingsETags["models"] = msg.ModelsETag
		}
		m.ClearNotices()
		if msg.Err == nil && msg.Name == "/effort" && !msg.EffortChanged && m.State == AppStateChat {
			m.Chat.effortDefault = msg.DefaultEffort
			m.Chat.effortDefaultSource = msg.DefaultEffortSource
			m.Chat.effortProfile = ""
			if profile := m.Profiles.Providers[m.Chat.Provider].Effort; profile != nil {
				m.Chat.effortProfile = *profile
			}
			m.Chat.openEffortSelector(msg.Available)
			return nil, true
		}
		if msg.Err != nil {
			m.AddError(chrome.OperationError(msg.Err, "Command error: ", msg.Name+" may have run. Check its result before running it again."))
			return m.refusedConfigurationCmd(msg.Err), true
		}
		if msg.Page != nil && m.State == AppStateChat && m.ActiveSession != nil {
			m.PageView = NewPageViewModel(m.Conn, m.ActiveSession.ID, msg.Name)
			m.PageView.setDoc(msg.Page)
			m.PageView.Busy = false
			m.PageView.SetSize(m.Width, m.Height)
			m.State = AppStatePageView
			return m.PageView.RefreshTickCmd(), true
		}
		m.AddNotice(msg.Message)
		if msg.EffortChanged && m.ActiveSession != nil {
			m.ActiveSession.Effort = msg.Effort
			m.ActiveSession.ETag = msg.ETag
			m.Chat.Effort = msg.Effort
			m.updateSession(*m.ActiveSession)
		}
		if msg.WindowChanged && m.ActiveSession != nil {
			m.ActiveSession.ContextWindow = msg.ContextWindow
			if msg.ETag != "" {
				m.ActiveSession.ETag = msg.ETag
			}
			m.updateSession(*m.ActiveSession)
			if msg.ContextWindow != nil {
				tokens := int(*msg.ContextWindow)
				m.Chat.window = &tokens
				if m.ActiveSession.Model != "" {
					model := m.ActiveSession.Model
					m.Chat.windowModel = &model
				}
			} else {
				m.Chat.window, m.Chat.windowModel = nil, nil
			}
		}
		return nil, true
	case profilesLoadedMsg:
		if msg.Gen != m.ProfileGen {
			return nil, true
		}
		m.ClearNotices()
		if msg.Err != nil {
			m.AddError("Could not load providers: " + msg.Err.Error())
		} else {
			m.Profiles = msg.Profiles
			notice := fmt.Sprintf("%s selected for new sessions", msg.Provider)
			if m.ActiveSession != nil {
				notice += fmt.Sprintf("; use /model to switch this session from %s", m.ActiveSession.Provider)
			}
			m.AddNotice(notice)
		}
		if m.StandaloneLogin {
			return tea.Quit, true
		}
		if msg.Err == nil && m.ActiveSession == nil && len(m.Sessions) == 0 {
			return m.newSessionCmd(), true
		}
		if m.ActiveSession == nil {
			m.State = AppStateSessionPicker
			m.updateSessionPickerItems()
			return nil, true
		}
		return m.returnToChat(), true
	}
	return nil, false
}

func (m *Workspace) loadProfilesCmd(provider string, gen int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		p, err := daemon.ProviderProfiles(context.Background(), conn)
		return profilesLoadedMsg{Profiles: p, Provider: provider, Err: err, Gen: gen}
	}
}

func (m *Workspace) loadCommandCatalogCmd(gen int) tea.Cmd {
	conn, hasSession := m.Conn, m.ActiveSession != nil
	var sessionID string
	if hasSession {
		sessionID = m.ActiveSession.ID
	}
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return commandCatalogLoadedMsg{Gen: gen}
		}

		cmds, err := daemon.ListSessionCommands(context.Background(), conn, sessionID)
		return commandCatalogLoadedMsg{Commands: cmds, Err: err, Gen: gen}
	}
}

// saveCapsCmd saves a model's cap change against the models settings as this
// app last read them.
func (m *Workspace) saveCapsCmd(msg ModelPickerCapsMsg) tea.Cmd {
	conn, caps := m.Conn, msg.Caps
	caps.ETag = m.SettingsETags["models"]
	return func() tea.Msg {
		etag, err := daemon.SetModelCaps(context.Background(), conn, caps)
		return modelCapsSavedMsg{Generation: msg.Generation, ETag: etag, Err: err}
	}
}

func (m *Workspace) changeModelCmd(model, provider, effort string, gen int) tea.Cmd {
	return m.changeModelAccessCmd(model, provider, effort, nil, false, gen)
}

func (m *Workspace) changeModelAccessCmd(model, provider, effort string, access *string, makeDefault bool, gen int) tea.Cmd {
	conn, hasSession := m.Conn, m.ActiveSession != nil
	var sessionID, currentProvider, etag string
	if hasSession {
		sessionID, currentProvider, etag = m.ActiveSession.ID, m.ActiveSession.Provider, m.ActiveSession.ETag
	}
	providersETag := m.Profiles.ETag
	profiles := maps.Clone(m.Profiles.Providers)
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return modelChangedMsg{Err: errors.New("no active session or connection"), SessionID: sessionID, Gen: gen}
		}

		if provider == "" {
			resolved, selected, resolveErr := daemon.ResolveSessionModel(config.Profiles{Active: currentProvider, Providers: profiles}, model)
			if resolveErr != nil {
				return modelChangedMsg{Err: resolveErr, SessionID: sessionID, Gen: gen}
			}
			provider, model = resolved, selected
		}
		selection, err := daemon.ChangeModel(context.Background(), conn, sessionID, daemon.ModelChangeRequest{Model: model, Provider: provider, Effort: effort, ETag: etag, DefaultETag: providersETag, MakeDefault: makeDefault, CyberAccess: access})
		if selection.Model == "" {
			return modelChangedMsg{Err: err, SessionID: sessionID, Gen: gen}
		}
		if profile, ok := profiles[selection.Provider]; ok {
			selection.Protocol = profile.Protocol
		}
		return modelChangedMsg{Selection: &selection, SessionID: sessionID, Gen: gen, Err: err}
	}
}

func (m *Workspace) executeCommandCmd(name, args string, gen int) tea.Cmd {
	var captured daemon.Session
	if m.ActiveSession != nil {
		captured = *m.ActiveSession
	}
	catalog := slices.Clone(m.CommandCatalog)
	conn, hasSession := m.Conn, m.ActiveSession != nil
	modelsETag := m.SettingsETags["models"]
	currentProfile := profilesForSession(m.Profiles, captured)
	var sessionID string
	if hasSession {
		sessionID = m.ActiveSession.ID
	}
	return func() tea.Msg {
		if conn == nil || !hasSession {
			return commandExecutedMsg{Name: name, Err: errors.New("no active session or connection"), Gen: gen}
		}

		snapshot := captured
		var res daemon.CommandResult
		var err error
		var acknowledgedModelsETag string
		switch name {
		case "/effort":
			var effort daemon.EffortResult
			if args == "" {
				effort, err = daemon.ReadEffort(context.Background(), conn, snapshot)
			} else {
				effort, err = daemon.SelectEffort(context.Background(), conn, snapshot, args)
			}
			res.Effort = &effort
		case "/compact-at":
			var compactAt daemon.CompactAtResult
			if strings.TrimSpace(args) == "" {
				compactAt, err = daemon.ReadCompactAt(context.Background(), conn, snapshot)
			} else {
				compactAt, err = daemon.SelectCompactAt(context.Background(), conn, snapshot, args)
			}
			res.CompactAt = &compactAt
			res.Message = compactAt.Message
		case "/raise-cap":
			enabled := true
			switch strings.TrimSpace(args) {
			case "", "on", "true":
			case "off", "false":
				enabled = false
			default:
				err = errors.New("use /raise-cap [on|off]")
			}
			if err != nil {
				break
			}
			models, readErr := daemon.ListProfileModels(context.Background(), conn, currentProfile)
			if readErr != nil {
				err = readErr
				break
			}
			capKey := ""
			for _, model := range models {
				if model.ID == snapshot.Model {
					capKey = model.CapKey
					break
				}
			}
			acknowledgedModelsETag, err = daemon.SetModelContextCap(context.Background(), conn, daemon.ModelContextCapRequest{CapKey: capKey, ETag: modelsETag, Enabled: enabled})
			res.Message = "Context cap preference saved."
		case "/reload":
			target := strings.TrimSpace(args)
			if target == "" {
				target = "both"
			}
			var reloaded daemon.SessionReloadResult
			reloaded, err = daemon.ReloadSession(context.Background(), conn, sessionID, daemon.ReloadRequest{Target: target})
			res.Message = reloaded.Message()
		case "/kernel":
			switch strings.TrimSpace(args) {
			case "", "upgrade":
				var upgraded daemon.KernelUpgradeResult
				upgraded, err = daemon.UpgradeKernel(context.Background(), conn, sessionID)
				res.Message = upgraded.Message()
			case "restart":
				var restarted daemon.KernelRestartResult
				restarted, err = daemon.RestartKernel(context.Background(), conn, sessionID)
				res.Message = restarted.Message()
			default:
				err = errors.New("use /kernel [upgrade|restart]")
			}
		case "/compact":
			var compacted daemon.CompactionResult
			compacted, err = daemon.CompactSession(context.Background(), conn, sessionID, strings.TrimSpace(args))
			res.Message = compacted.Message()
		default:
			// A name can carry a read and a change; typed text picks the one
			// that takes arguments.
			index := slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool {
				return item.Name == name && args != "" && len(item.Arguments) > 0
			})
			if index < 0 {
				index = slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool { return item.Name == name })
			}
			if index < 0 {
				err = fmt.Errorf("command %s is not in the loaded catalog", name)
				break
			}
			command := catalog[index]
			arguments, parseErr := daemon.ParseCommandArguments(command, args)
			if parseErr != nil {
				err = parseErr
				break
			}
			res, err = daemon.InvokeDeclaredCommand(context.Background(), conn, snapshot, command, arguments)
		}

		if err != nil {
			return commandExecutedMsg{Name: name, Err: err, Gen: gen}
		}

		msg := fmt.Sprintf("%s done", name)
		var newEffort string
		if res.Effort != nil {
			if args == "" {
				return commandExecutedMsg{Name: name, Available: res.Effort.Available, DefaultEffort: res.Effort.DefaultEffort, DefaultEffortSource: res.Effort.DefaultEffortSource, SessionID: sessionID, Gen: gen}
			}
			newEffort = res.Effort.Effort
			if res.Effort.Message != "" {
				msg = res.Effort.Message
			}
		} else if res.Message != "" {
			msg = res.Message
		}

		return commandExecutedMsg{Name: name, Message: msg, Page: res.Page, Effort: newEffort, ContextWindow: func() *int64 {
			if res.CompactAt != nil {
				return res.CompactAt.ContextWindow
			}
			return nil
		}(), ModelsETag: acknowledgedModelsETag, ETag: func() string {
			if res.Effort != nil {
				return res.Effort.ETag
			}
			if res.CompactAt != nil {
				return res.CompactAt.ETag
			}
			return ""
		}(), EffortChanged: res.Effort != nil, WindowChanged: res.CompactAt != nil && strings.TrimSpace(args) != "", SessionID: sessionID, Gen: gen}
	}
}

func profilesForSession(profiles config.Profiles, session daemon.Session) config.Settings {
	profile := profiles.Providers[session.Provider]
	profile.ProfileName = session.Provider
	return profile
}

func (m *Workspace) handleCommandInvocation(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case ChatExecuteCommandMsg:
		if slices.ContainsFunc(m.CommandCatalog, func(command daemon.SessionCommand) bool {
			return command.Name == msg.Name && command.Delivery == "input"
		}) {
			var commands []tea.Cmd
			m.Chat.handleSubmittedCommand(strings.TrimSpace(msg.Name+" "+msg.Args), &commands)
			return tea.Batch(commands...), true
		}
		switch msg.Name {
		case "/personas":
			return m.openPersonasPage(), true
		case "/persona":
			if m.ActiveSession == nil {
				return nil, true
			}
			idle := m.Chat.Status.Idle
			if m.Chat.connecting() {
				idle = m.ActiveSession.Status.Idle
			}
			if idle {
				return m.openSessionPersonaPicker(), true
			}
			m.Chat.AddError("Change persona only while the session is idle.")
			return nil, true
		case "/login", "/accounts":
			return m.openLogin(msg.Args), true
		case "/model":
			if msg.Args != "" {
				m.ModelGen++
				return m.changeModelCmd(msg.Args, "", "", m.ModelGen), true
			}
			return m.openModelPicker(), true
		case "/work", "/paperclips":
			if m.ActiveSession == nil {
				return nil, true
			}
			if strings.TrimSpace(msg.Args) == "" {
				return func() tea.Msg { return ChatOpenPageMsg{Command: msg.Name} }, true
			}
			m.PageView = NewPageViewModel(m.Conn, m.ActiveSession.ID, msg.Name)
			m.PageView.SetSize(m.Width, m.Height)
			m.State = AppStatePageView
			return m.PageView.shortcutCmd(msg.Args), true
		case "/link":
			if m.ActiveSession == nil {
				return nil, true
			}
			action, target, _ := strings.Cut(strings.TrimSpace(msg.Args), " ")
			if action == "add" && strings.TrimSpace(target) != "" {
				snapshot := *m.ActiveSession
				conn := m.Conn
				m.PageView = NewPageViewModel(conn, snapshot.ID, "/links")
				m.PageView.SetSize(m.Width, m.Height)
				m.State = AppStatePageView
				gen := m.PageView.Generation
				return func() tea.Msg {
					doc, err := daemon.PrepareLinkMerge(context.Background(), conn, snapshot, strings.TrimSpace(target))
					return pageLoadedMsg{Doc: doc, Err: err, Gen: gen}
				}, true
			}
			return func() tea.Msg { return ChatOpenPageMsg{Command: "/links"} }, true
		case "/new":
			return m.newSessionCmd(), true
		case "/agents":
			return func() tea.Msg { return ChatOpenAgentsMsg{} }, true
		case "/sessions", "/a":
			return m.openSessions(), true
		case "/extensions", "/plugins":
			return m.openExtensionPicker(), true
		case "/settings":
			return m.openSettings(), true
		case "/config":
			return m.openConfigPage(), true
		case "/tree":
			return m.openTreePicker(false), true
		case "/fork":
			return m.openTreePicker(true), true
		case "/quota":
			return m.openQuota(), true
		case "/usage":
			return m.openUsage(), true
		case "/cd":
			if m.ActiveSession != nil && m.ActiveSession.MovePending != nil {
				return m.reopenChecklist(m.ActiveSession.ID), true
			}
			if msg.Args == "" || m.ActiveSession == nil {
				return m.openFolderPicker(nil), true
			}
			if target, remote := cdTarget(m.ActiveSession.Workspace, msg.Args); remote {
				return m.askCD(target, nil), true
			}
			return moveCmd(daemonFolders{conn: m.Conn, condition: m.sessionCondition}, m.ActiveSession.ID, m.ActiveSession.Workspace, msg.Args, nil), true
		case "/context":
			return m.openContextInspector(), true
		default:
			m.CommandGen++
			return m.executeCommandCmd(msg.Name, msg.Args, m.CommandGen), true
		}
	}
	return nil, false
}
