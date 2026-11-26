package daemon

import (
	"context"
	"io"
	"net/http"
	"slices"

	"albedo/cli/internal/daemon/protocol"
)

type ExtensionSummary struct {
	Name, Title, Description, Quarantined, SessionETag, GlobalETag string
	// Shelf is where the extension is shown (memory, reach, channels,
	// providers, builtins); Summary is its one line, or empty.
	Shelf, Summary                              string
	Tools, PythonModules, Requires, Plugins     []string
	Enabled, Context, Overridden, GlobalEnabled bool
}
type ExtensionSelectionRequest struct {
	Name, Scope, ETag string
	Enabled           *bool
}

func ListExtensions(ctx context.Context, conn *Connection, session string) ([]ExtensionSummary, error) {
	catalog, err := GetCapabilityCatalog(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	configuration, err := GetSessionConfiguration(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	settings, err := GetSettings(ctx, conn)
	if err != nil {
		return nil, err
	}
	result := []ExtensionSummary{}
	for _, candidate := range catalog.Candidates {
		if candidate.Kind != "extensions" {
			continue
		}
		quarantine := ""
		if candidate.Quarantined {
			quarantine = value(candidate.Diagnostic)
		}
		item := ExtensionSummary{Name: candidate.ID, Title: candidate.Title, Description: value(candidate.Description), Quarantined: quarantine, Enabled: candidate.EffectiveEnabled, Overridden: candidate.SessionOverride != nil, GlobalEnabled: candidate.GlobalPreference == nil || *candidate.GlobalPreference, Requires: candidate.Dependencies, SessionETag: configuration.ETag, GlobalETag: settings.ETags["extensions"]}
		if candidate.Extension != nil {
			item.Context = candidate.Extension.Context
			item.Tools = candidate.Extension.Tools
			item.PythonModules = candidate.Extension.PythonModules
			item.Plugins = candidate.Extension.Plugins
			item.Shelf = candidate.Extension.Shelf
			item.Summary = value(candidate.Extension.Summary)
		}
		result = append(result, item)
	}
	return result, nil
}

// ACPCompaction is the compaction choices this session has and the one it uses,
// empty when it follows the compiled default.
type ACPCompaction struct {
	Strategies []string
	Current    string
}

// CompactionStrategies lists the compaction extensions available to this session
// and names the one it currently uses.
func CompactionStrategies(ctx context.Context, conn *Connection, session string) (ACPCompaction, error) {
	installed, err := ListExtensions(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	state := ACPCompaction{Strategies: []string{}}
	for _, item := range installed {
		if item.Quarantined != "" || !slices.Contains(item.Plugins, "compaction") {
			continue
		}
		state.Strategies = append(state.Strategies, item.Name)
		if item.Enabled && item.Overridden && state.Current == "" {
			state.Current = item.Name
		}
	}
	slices.Sort(state.Strategies)
	return state, nil
}

// PatchSessionCompactionStrategy changes only this session's compaction
// extension selection; nil clears that selection.
func PatchSessionCompactionStrategy(ctx context.Context, conn *Connection, session string, strategy *string, token string) (ACPCompaction, error) {
	state, err := CompactionStrategies(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	if strategy != nil && !slices.Contains(state.Strategies, *strategy) {
		return ACPCompaction{}, fieldError("compaction strategy")
	}
	configuration, err := GetSessionConfiguration(ctx, conn, session)
	if err != nil {
		return ACPCompaction{}, err
	}
	changes := map[string]*bool{}
	for _, name := range state.Strategies {
		switch {
		case strategy == nil:
			changes[name] = nil
		case name == *strategy:
			enabled := true
			changes[name] = &enabled
		default:
			disabled := false
			changes[name] = &disabled
		}
	}
	body := protocol.SessionPatch{Selection: protocol.SetPatch(protocol.SelectionPatch{Extensions: protocol.SetNullablePatch(changes)})}
	params := &protocol.PatchSessionParams{IfMatch: configuration.ETag}
	headers := http.Header{}
	if token != "" {
		params.AlbedoAttachmentToken = &token
		headers.Set("Albedo-Attachment-Token", token)
	}
	err = executeMutation(ctx, conn, operation{
		Name: "set session compaction strategy",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewPatchSessionRequestWithBody(base, protocol.ID(session), params, "application/merge-patch+json", body)
		},
		Body:    body,
		Headers: headers,
		Policy:  noRecovery,
	}, []int{200}, func([]byte, int) error { return nil })
	if err != nil {
		return ACPCompaction{}, err
	}
	return CompactionStrategies(ctx, conn, session)
}

func SelectExtension(ctx context.Context, conn *Connection, session string, request ExtensionSelectionRequest) ([]ExtensionSummary, error) {
	if request.Scope == "global" {
		var change protocol.ExtensionSettingsChange
		err := patchSettingsGroup(ctx, conn, "extensions", request.ETag, protocol.ExtensionSettingsPatch{Defaults: protocol.SetPatch(map[string]*bool{request.Name: request.Enabled})}, &change)
		if err != nil {
			return nil, err
		}
	} else {
		if _, err := setSelection(ctx, conn, session, "extensions", request.Name, "", request.Scope, request.ETag, request.Enabled); err != nil {
			return nil, err
		}
	}
	return ListExtensions(ctx, conn, session)
}
