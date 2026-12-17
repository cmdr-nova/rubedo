package tui

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

func (m *Workspace) handleCommandResults(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case modelChangedMsg:
		return m.handleModelChangedMsg(msg), true
	case commandExecutedMsg:
		return m.handleCommandExecutedMsg(msg), true
	case profilesLoadedMsg:
		return m.handleProfilesLoadedMsg(msg), true
	}
	return nil, false
}

func (m *Workspace) handleModelChangedMsg(msg modelChangedMsg) tea.Cmd {
	if msg.Gen != m.ModelGen || m.ActiveSession == nil || msg.SessionID != m.ActiveSession.ID {
		return nil
	}
	if msg.Selection != nil {
		m.applyModelSelection(msg.Selection)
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
		return m.refusedConfigurationCmd(msg.Err)
	}
	if msg.Selection != nil {
		return m.Chat.modelNameCmd()
	}
	return nil
}

func (m *Workspace) applyModelSelection(selected *daemon.ModelSelection) {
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

func (m *Workspace) handleCommandExecutedMsg(msg commandExecutedMsg) tea.Cmd {
	if !m.matchesCommandResult(msg) {
		return nil
	}
	m.recordModelsETag(msg.ModelsETag)
	m.ClearNotices()
	if msg.Err != nil {
		m.AddError(chrome.OperationError(msg.Err, "Command error: ", msg.Name+" may have run. Check its result before running it again."))
		return m.refusedConfigurationCmd(msg.Err)
	}
	if msg.Name == "/effort" && !msg.EffortChanged && m.State == AppStateChat {
		m.openEffortFromCommand(msg)
		return nil
	}
	if msg.Page != nil && m.State == AppStateChat && m.ActiveSession != nil {
		return m.openPageFromCommand(msg.Name, msg.Page)
	}
	m.AddNotice(msg.Message)
	m.applyCommandSessionUpdates(msg)
	return nil
}

func (m *Workspace) matchesCommandResult(msg commandExecutedMsg) bool {
	if msg.Gen != m.CommandGen {
		return false
	}
	return msg.SessionID == "" || (m.ActiveSession != nil && msg.SessionID == m.ActiveSession.ID)
}

func (m *Workspace) recordModelsETag(etag string) {
	if etag == "" {
		return
	}
	if m.SettingsETags == nil {
		m.SettingsETags = map[string]string{}
	}
	m.SettingsETags["models"] = etag
}

func (m *Workspace) openEffortFromCommand(msg commandExecutedMsg) {
	m.Chat.effortDefault = msg.DefaultEffort
	m.Chat.effortDefaultSource = msg.DefaultEffortSource
	m.Chat.effortProfile = ""
	if profile := m.Profiles.Providers[m.Chat.Provider].Effort; profile != nil {
		m.Chat.effortProfile = *profile
	}
	m.Chat.openEffortSelector(msg.Available)
}

func (m *Workspace) openPageFromCommand(name string, page *PageDocument) tea.Cmd {
	m.PageView = NewPageViewModel(m.Conn, m.ActiveSession.ID, name)
	m.PageView.setDoc(page)
	m.PageView.Busy = false
	m.PageView.SetSize(m.Width, m.Height)
	m.State = AppStatePageView
	return m.PageView.RefreshTickCmd()
}

func (m *Workspace) applyCommandSessionUpdates(msg commandExecutedMsg) {
	if m.ActiveSession == nil {
		return
	}
	if msg.EffortChanged {
		m.ActiveSession.Effort = msg.Effort
		m.ActiveSession.ETag = msg.ETag
		m.Chat.Effort = msg.Effort
		m.updateSession(*m.ActiveSession)
	}
	if msg.WindowChanged {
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
}

func (m *Workspace) handleProfilesLoadedMsg(msg profilesLoadedMsg) tea.Cmd {
	if msg.Gen != m.ProfileGen {
		return nil
	}
	m.ClearNotices()
	if msg.Err != nil {
		m.AddError("Could not load providers: " + msg.Err.Error())
	} else {
		m.Profiles = msg.Profiles
		notice := msg.Provider + " selected for new sessions"
		if m.ActiveSession != nil {
			notice += "; use /model to switch this session from " + m.ActiveSession.Provider
		}
		m.AddNotice(notice)
	}
	if m.StandaloneLogin {
		return tea.Quit
	}
	if msg.Err == nil && m.ActiveSession == nil && len(m.Sessions) == 0 {
		return m.newSessionCmd()
	}
	if m.ActiveSession == nil {
		m.State = AppStateSessionPicker
		m.updateSessionPickerItems()
		return nil
	}
	return m.returnToChat()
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

		res, acknowledgedModelsETag, err := invokeSessionCommand(conn, captured, currentProfile, catalog, modelsETag, sessionID, name, args)
		if err != nil {
			return commandExecutedMsg{Name: name, Err: err, Gen: gen}
		}
		return buildCommandExecutedMsg(name, args, sessionID, gen, res, acknowledgedModelsETag)
	}
}

func invokeSessionCommand(
	conn *daemon.Connection,
	snapshot daemon.Session,
	currentProfile config.Settings,
	catalog []daemon.SessionCommand,
	modelsETag, sessionID, name, args string,
) (daemon.CommandResult, string, error) {
	ctx := context.Background()
	var res daemon.CommandResult
	var err error
	switch name {
	case "/effort":
		var effort daemon.EffortResult
		if args == "" {
			effort, err = daemon.ReadEffort(ctx, conn, snapshot)
		} else {
			effort, err = daemon.SelectEffort(ctx, conn, snapshot, args)
		}
		res.Effort = &effort
	case "/compact-at":
		var compactAt daemon.CompactAtResult
		if strings.TrimSpace(args) == "" {
			compactAt, err = daemon.ReadCompactAt(ctx, conn, snapshot)
		} else {
			compactAt, err = daemon.SelectCompactAt(ctx, conn, snapshot, args)
		}
		res.CompactAt = &compactAt
		res.Message = compactAt.Message
	case "/raise-cap":
		return executeRaiseCapCommand(ctx, conn, snapshot, currentProfile, modelsETag, args)
	case "/reload":
		target := strings.TrimSpace(args)
		if target == "" {
			target = "both"
		}
		if target == "personas" {
			var reloaded daemon.PersonaReloadResult
			reloaded, err = daemon.ReloadPersonas(ctx, conn, snapshot.Workspace)
			res.Message = reloaded.Message()
			break
		}
		var reloaded daemon.SessionReloadResult
		reloaded, err = daemon.ReloadSession(ctx, conn, sessionID, daemon.ReloadRequest{Target: target})
		res.Message = reloaded.Message()
	case "/kernel":
		res.Message, err = executeKernelCommand(ctx, conn, sessionID, args)
	case "/compact":
		var compacted daemon.CompactionResult
		compacted, err = daemon.CompactSession(ctx, conn, sessionID, strings.TrimSpace(args))
		res.Message = compacted.Message()
	default:
		res, err = executeCatalogCommand(ctx, conn, snapshot, catalog, name, args)
	}
	return res, "", err
}

func executeRaiseCapCommand(
	ctx context.Context,
	conn *daemon.Connection,
	snapshot daemon.Session,
	currentProfile config.Settings,
	modelsETag, args string,
) (daemon.CommandResult, string, error) {
	enabled := true
	switch strings.TrimSpace(args) {
	case "", "on", "true":
	case "off", "false":
		enabled = false
	default:
		return daemon.CommandResult{}, "", errors.New("use /raise-cap [on|off]")
	}
	models, err := daemon.ListProfileModels(ctx, conn, currentProfile)
	if err != nil {
		return daemon.CommandResult{}, "", err
	}
	listed := ""
	for _, model := range models {
		if model.ID == snapshot.Model {
			listed = model.ID
			break
		}
	}
	acknowledgedModelsETag, err := daemon.SetModelContextCap(ctx, conn, daemon.ModelContextCapRequest{Model: listed, ETag: modelsETag, Enabled: enabled})
	return daemon.CommandResult{Message: "Context cap preference saved."}, acknowledgedModelsETag, err
}

func executeKernelCommand(ctx context.Context, conn *daemon.Connection, sessionID, args string) (string, error) {
	switch strings.TrimSpace(args) {
	case "", "upgrade":
		upgraded, err := daemon.UpgradeKernel(ctx, conn, sessionID)
		return upgraded.Message(), err
	case "restart":
		restarted, err := daemon.RestartKernel(ctx, conn, sessionID)
		return restarted.Message(), err
	default:
		return "", errors.New("use /kernel [upgrade|restart]")
	}
}

func executeCatalogCommand(
	ctx context.Context,
	conn *daemon.Connection,
	snapshot daemon.Session,
	catalog []daemon.SessionCommand,
	name, args string,
) (daemon.CommandResult, error) {
	// A name can carry a read and a change; typed text picks the one
	// that takes arguments.
	index := slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool {
		return item.Name == name && args != "" && len(item.Arguments) > 0
	})
	if index < 0 {
		index = slices.IndexFunc(catalog, func(item daemon.SessionCommand) bool { return item.Name == name })
	}
	if index < 0 {
		return daemon.CommandResult{}, fmt.Errorf("command %s is not in the loaded catalog", name)
	}
	command := catalog[index]
	arguments, err := daemon.ParseCommandArguments(command, args)
	if err != nil {
		return daemon.CommandResult{}, err
	}
	return daemon.InvokeDeclaredCommand(ctx, conn, snapshot, command, arguments)
}

func buildCommandExecutedMsg(name, args, sessionID string, gen int, res daemon.CommandResult, acknowledgedModelsETag string) commandExecutedMsg {
	msg := name + " done"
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
	var contextWindow *int64
	if res.CompactAt != nil {
		contextWindow = res.CompactAt.ContextWindow
	}
	var etag string
	switch {
	case res.Effort != nil:
		etag = res.Effort.ETag
	case res.CompactAt != nil:
		etag = res.CompactAt.ETag
	}
	return commandExecutedMsg{
		Name:          name,
		Message:       msg,
		Page:          res.Page,
		Effort:        newEffort,
		ContextWindow: contextWindow,
		ModelsETag:    acknowledgedModelsETag,
		ETag:          etag,
		EffortChanged: res.Effort != nil,
		WindowChanged: res.CompactAt != nil && strings.TrimSpace(args) != "",
		SessionID:     sessionID,
		Gen:           gen,
	}
}

func profilesForSession(profiles config.Profiles, session daemon.Session) config.Settings {
	profile := profiles.Providers[session.Provider]
	profile.ProfileName = session.Provider
	return profile
}

func (m *Workspace) handleCommandInvocation(msg tea.Msg) (tea.Cmd, bool) {
	cmdMsg, ok := msg.(ChatExecuteCommandMsg)
	if !ok {
		return nil, false
	}
	if slices.ContainsFunc(m.CommandCatalog, func(command daemon.SessionCommand) bool {
		return command.Name == cmdMsg.Name && command.Delivery == "input"
	}) {
		var commands []tea.Cmd
		m.Chat.handleSubmittedCommand(strings.TrimSpace(cmdMsg.Name+" "+cmdMsg.Args), &commands)
		return tea.Batch(commands...), true
	}
	if cmd, handled := m.handleBuiltInCommand(cmdMsg); handled {
		return cmd, true
	}
	m.CommandGen++
	return m.executeCommandCmd(cmdMsg.Name, cmdMsg.Args, m.CommandGen), true
}

func (m *Workspace) handleBuiltInCommand(msg ChatExecuteCommandMsg) (tea.Cmd, bool) {
	switch msg.Name {
	case "/login", "/accounts":
		return m.openLogin(msg.Args), true
	case "/model":
		if msg.Args != "" {
			m.ModelGen++
			return m.changeModelCmd(msg.Args, "", "", m.ModelGen), true
		}
		return m.openModelPicker(), true
	case "/work", "/paperclips":
		return m.invokeWorkPageCommand(msg.Name, msg.Args), true
	case "/link":
		return m.invokeLinkCommand(msg.Args), true
	case "/cd":
		return m.invokeCDCommand(msg.Args), true
	case "/new":
		return m.newSessionCmd(), true
	case "/agents":
		return func() tea.Msg { return ChatOpenAgentsMsg{} }, true
	case "/persona":
		return m.invokePersonaCommand(), true
	}
	return m.handleBuiltInScreenCommand(msg.Name)
}

func (m *Workspace) handleBuiltInScreenCommand(name string) (tea.Cmd, bool) {
	switch name {
	case "/personas":
		return m.openPersonasPage(), true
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
	case "/context":
		return m.openContextInspector(), true
	}
	return nil, false
}

func (m *Workspace) invokePersonaCommand() tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	idle := m.Chat.Status.Idle
	if m.Chat.connecting() {
		idle = m.ActiveSession.Status.Idle
	}
	if idle {
		return m.openSessionPersonaPicker()
	}
	m.Chat.AddError("Change persona only while the session is idle.")
	return nil
}

func (m *Workspace) invokeWorkPageCommand(name, args string) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	if strings.TrimSpace(args) == "" {
		return func() tea.Msg { return ChatOpenPageMsg{Command: name} }
	}
	m.PageView = NewPageViewModel(m.Conn, m.ActiveSession.ID, name)
	m.PageView.SetSize(m.Width, m.Height)
	m.State = AppStatePageView
	return m.PageView.shortcutCmd(args)
}

func (m *Workspace) invokeLinkCommand(args string) tea.Cmd {
	if m.ActiveSession == nil {
		return nil
	}
	action, target, _ := strings.Cut(strings.TrimSpace(args), " ")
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
		}
	}
	return func() tea.Msg { return ChatOpenPageMsg{Command: "/links"} }
}

func (m *Workspace) invokeCDCommand(args string) tea.Cmd {
	if m.ActiveSession != nil && m.ActiveSession.MovePending != nil {
		return m.reopenChecklist(m.ActiveSession.ID)
	}
	if args == "" || m.ActiveSession == nil {
		return m.openFolderPicker(nil)
	}
	if target, remote := cdTarget(m.ActiveSession.Workspace, args); remote {
		return m.askCD(target, nil)
	}
	return moveCmd(daemonFolders{conn: m.Conn, condition: m.sessionCondition}, m.ActiveSession.ID, m.ActiveSession.Workspace, args, nil)
}
