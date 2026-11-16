package app

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
)

// ACPConnection owns HTTP workflows; the protocol controller owns observation policy.
type ACPConnection struct {
	connection *daemon.Connection
	token      string
}

type ACPModels struct {
	Current              string
	Available            []string
	Efforts              map[string][]string
	CurrentEffort        string
	ContextOptions       map[string][]int
	CurrentContextWindow *int
	Strategies           []string
	CurrentStrategy      string
}

func (a *ACPConnection) Models(ctx context.Context) (ACPModels, error) {
	profiles, err := daemon.ProviderProfiles(ctx, a.connection)
	if err != nil {
		return ACPModels{}, err
	}
	models := ACPModels{Efforts: map[string][]string{}, ContextOptions: map[string][]int{}}
	for _, catalog := range configuredModels(ctx, a.connection, profiles) {
		for _, model := range catalog.models {
			id := catalog.provider + "/" + model
			models.Available = append(models.Available, id)
		}
	}
	for provider, settings := range profiles.Providers {
		catalog, _ := daemon.ListProfileModels(ctx, a.connection, settings)
		for _, model := range catalog {
			id := provider + "/" + model.ID
			if len(model.Efforts) > 0 {
				values := make([]string, 0, len(model.Efforts))
				for _, effort := range model.Efforts {
					values = append(values, effort)
				}
				models.Efforts[id] = values
			}
			seen := map[int]bool{}
			windows := []int{}
			for _, tokens := range []int{model.Context, model.MaxContext, model.CompactAt} {
				if tokens > 0 && !seen[tokens] {
					seen[tokens] = true
					windows = append(windows, tokens)
				}
			}
			if len(windows) > 0 {
				models.ContextOptions[id] = windows
			}
		}
	}
	return models, nil
}

// ACPModel is the session-scoped metadata for one configured model.
type ACPModel struct {
	ID      string
	Efforts []string
	Windows []int
}

// SessionModel reads the catalog for this session's exact account. A generic
// profile catalog can omit levels that only the session's provider answers.
func (a *ACPConnection) SessionModel(ctx context.Context, session, id string) (ACPModel, error) {
	info, err := daemon.GetSession(ctx, a.connection, session)
	if err != nil {
		return ACPModel{}, err
	}
	provider, modelID := info.Provider, info.Model
	if named, rest, ok := strings.Cut(id, "/"); ok && named != "" && rest != "" {
		provider, modelID = named, rest
	}
	models, err := daemon.ListSessionProfileModels(ctx, a.connection, session, provider)
	if err != nil {
		return ACPModel{}, err
	}
	for _, model := range models {
		if model.ID != modelID {
			continue
		}
		windows := []int{}
		seen := map[int]bool{}
		for _, tokens := range []int{model.Context, model.MaxContext, model.CompactAt} {
			if tokens > 0 && !seen[tokens] {
				seen[tokens] = true
				windows = append(windows, tokens)
			}
		}
		return ACPModel{ID: provider + "/" + model.ID, Efforts: model.Efforts, Windows: windows}, nil
	}
	return ACPModel{}, fmt.Errorf("model %q has no session metadata", id)
}

func (models ACPModels) WithCurrent(current string) ACPModels {
	models.Current = current
	if !slices.Contains(models.Available, current) {
		models.Available = append(models.Available, current)
	}
	return models
}

// CompactionOptions reads the strategies available to this ACP session.
func (a *ACPConnection) CompactionOptions(ctx context.Context, session string) (ACPModels, error) {
	state, err := daemon.CompactionStrategies(ctx, a.connection, session)
	return ACPModels{Strategies: state.Strategies, CurrentStrategy: state.Current}, err
}

// SetCompactionStrategy writes only this session's strategy selection.
func (a *ACPConnection) SetCompactionStrategy(ctx context.Context, session, strategy string) (ACPModels, error) {
	state, err := daemon.PatchSessionCompactionStrategy(ctx, a.connection, session, strategy, a.token)
	return ACPModels{Strategies: state.Strategies, CurrentStrategy: state.Current}, err
}

func (a *ACPConnection) CurrentModel(ctx context.Context, id string) (string, error) {
	session, err := daemon.GetSession(ctx, a.connection, id)
	return session.Provider + "/" + session.Model, err
}

// SetModel returns the selected model; nil Available keeps the adapter's cached choices.
func (a *ACPConnection) SetModel(ctx context.Context, id, value string) (ACPModels, error) {
	profiles, err := daemon.ProviderProfiles(ctx, a.connection)
	if err != nil {
		return ACPModels{}, err
	}
	provider, model, err := daemon.ResolveSessionModel(profiles, value)
	if err != nil {
		return ACPModels{}, &daemon.APIError{StatusCode: 400, Code: "model_unavailable", Message: err.Error()}
	}
	if provider+"/"+model != value {
		return ACPModels{}, &daemon.APIError{StatusCode: 400, Code: "model_unavailable", Message: "The selected provider is no longer configured; resume to refresh models"}
	}
	if err = switchModel(ctx, a.connection, id, modelChoice{provider, model}, a.token); err != nil {
		return ACPModels{}, err
	}
	models, err := a.Models(ctx)
	if err != nil {
		return ACPModels{Current: value}, nil
	}
	return models.WithCurrent(value), nil
}

func (s *Service) ConnectACP(ctx context.Context, token string) (*ACPConnection, error) {
	conn, err := s.Connect(ctx)
	if err != nil {
		return nil, err
	}
	info, err := daemon.ProbeServer(ctx, conn)
	if err != nil {
		return nil, err
	}
	if info.Capabilities["acp_attachment"] < 3 {
		return nil, &daemon.APIError{Code: "daemon_incompatible", Message: "Run `albedo daemon --restart` in a terminal to enable ACP."}
	}
	return &ACPConnection{connection: conn, token: token}, nil
}
func (a *ACPConnection) New(ctx context.Context, cwd string, servers []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	profiles, err := daemon.ProviderProfiles(ctx, a.connection)
	if err != nil {
		return protocol.ACPAttachment{}, err
	}
	_, configured := profiles.Providers[profiles.Active]
	if profiles.Active == "" || !configured {
		return protocol.ACPAttachment{}, &daemon.APIError{Code: "provider_missing", Message: "Run `albedo login` in a terminal, then try again."}
	}
	id, err := daemon.CreateACPSession(ctx, a.connection, a.token, protocol.ACPSessionRequest{Kind: "acp", Workspace: cwd, MCPServers: servers})
	if err != nil {
		return protocol.ACPAttachment{}, err
	}
	return a.Resume(ctx, id, cwd, servers)
}
func (a *ACPConnection) Resume(ctx context.Context, id, cwd string, servers []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	return daemon.AttachACP(ctx, a.connection, id, a.token, protocol.ACPAttachRequest{Workspace: cwd, MCPServers: servers})
}
func (a *ACPConnection) Prepare(id string, blocks []json.RawMessage) (*daemon.OperationHandle, error) {
	return daemon.NewACPInput(id, a.token, blocks)
}
func (a *ACPConnection) Submit(ctx context.Context, handle *daemon.OperationHandle) error {
	_, err := daemon.SubmitOperation(ctx, a.connection, handle)
	return err
}
func (a *ACPConnection) Renew(ctx context.Context, id string) error {
	return daemon.RenewACP(ctx, a.connection, id, a.token)
}
func (a *ACPConnection) Release(ctx context.Context, id string) error {
	return daemon.ReleaseACP(ctx, a.connection, id, a.token)
}
func (a *ACPConnection) Observer(id string, cursor protocol.Cursor) *daemon.ChatClient {
	client := daemon.NewChatClient(a.connection, id)
	client.SeedCursor(cursor)
	return client
}

func (a *ACPConnection) Cancel(ctx context.Context, session, id string) (protocol.InputCancellation, error) {
	return daemon.NewChatClient(a.connection, session).CancelInput(ctx, id, a.token)
}

func (a *ACPConnection) Compact(ctx context.Context, id string) (daemon.CompactionResult, error) {
	return daemon.CompactSessionWithToken(ctx, a.connection, id, "", a.token)
}

func (a *ACPConnection) CurrentContextWindow(ctx context.Context, id string) (*int, error) {
	configuration, err := daemon.GetSessionConfiguration(ctx, a.connection, id)
	if err != nil {
		return nil, err
	}
	if configuration.Value.ContextWindow == nil {
		return nil, nil
	}
	window := int(*configuration.Value.ContextWindow)
	return &window, nil
}

func (a *ACPConnection) SetContextWindow(ctx context.Context, id string, tokens int) (ACPModels, error) {
	configuration, err := daemon.PatchSessionContextWindow(ctx, a.connection, id, tokens, a.token)
	if err != nil {
		return ACPModels{}, err
	}
	models, err := a.Models(ctx)
	if err != nil {
		models = ACPModels{}
	}
	if configuration.Value.ContextWindow != nil {
		window := int(*configuration.Value.ContextWindow)
		models.CurrentContextWindow = &window
	}
	return models, nil
}

func (a *ACPConnection) CurrentEffort(ctx context.Context, id string) (string, error) {
	configuration, err := daemon.GetSessionConfiguration(ctx, a.connection, id)
	if err != nil || configuration.Value.Effort == nil {
		return "inherit", err
	}
	return *configuration.Value.Effort, nil
}

func (a *ACPConnection) SetEffort(ctx context.Context, id, value string) (ACPModels, error) {
	configuration, err := daemon.PatchSessionEffort(ctx, a.connection, id, value, a.token)
	if err != nil {
		return ACPModels{}, err
	}
	models, err := a.Models(ctx)
	if err != nil {
		models = ACPModels{}
	}
	if configuration.Value.Effort != nil {
		models.CurrentEffort = *configuration.Value.Effort
	}
	return models, nil
}

func (a *ACPConnection) Delete(ctx context.Context, id string) error {
	configuration, err := daemon.GetSessionConfiguration(ctx, a.connection, id)
	if err != nil {
		return err
	}
	result, err := daemon.DeleteSession(ctx, a.connection, id, false, daemon.SessionCondition{ETag: configuration.ETag})
	if err != nil {
		return err
	}
	if !result.OK {
		return &daemon.APIError{StatusCode: 409, Code: "session_delete_incomplete", Message: result.Message}
	}
	return nil
}

func (a *ACPConnection) List(ctx context.Context, cwd, cursor *string) (protocol.SessionPage, error) {
	return daemon.ListACPSessions(ctx, a.connection, cwd, cursor)
}
func (a *ACPConnection) History(ctx context.Context, id string, cursor daemon.ACPHistoryCursor, cutoff int64) ([]daemon.StreamEvent, daemon.ACPHistoryCursor, error) {
	return daemon.ACPHistory(ctx, a.connection, id, cursor, cutoff)
}
