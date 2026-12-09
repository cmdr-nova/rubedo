package daemon

import (
	"context"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

type CapabilityCatalog struct {
	Workspace, Revision string
	Extensions          map[string]bool
	Diagnostics         []string
	Candidates          []CatalogCandidate
	Commands            []SessionCommand
	Pages               []*PageDocument
}
type CatalogCandidate struct {
	Description, ResolvedSource, PreferenceKey, Diagnostic, ShadowedBy *string
	GlobalPreference, SessionOverride                                  *bool
	ID, Kind, Title, Source                                            string
	Valid, EffectiveEnabled, Eligible, Quarantined                     bool
	Dependencies                                                       []string
	Extension                                                          *protocol.ExtensionMetadata
}
type CatalogCapabilityRequest struct {
	Revision, ID, Kind, Scope, ETag string
	Enabled                         *bool
}

type CatalogDiscoveryError struct{ Code, Detail string }

func (e *CatalogDiscoveryError) Error() string { return e.Detail }

func GetCapabilityCatalog(ctx context.Context, conn *Connection, session string) (CapabilityCatalog, error) {
	return readCapabilityCatalog(ctx, conn, session, true)
}

func readCapabilityCatalog(ctx context.Context, conn *Connection, session string, withDiscovery bool) (CapabilityCatalog, error) {
	var result CapabilityCatalog
	result.Extensions = map[string]bool{}
	result.Candidates = []CatalogCandidate{}
	result.Commands = []SessionCommand{}
	params := protocol.GetCatalogParams{Limit: new(int64(200))}
	state := catalogPageState{
		withDiscovery:  withDiscovery,
		first:          true,
		seenCandidates: map[string]bool{},
		seenCommands:   map[string]bool{},
		seenTokens:     map[string]bool{},
	}
	for {
		var catalog protocol.Catalog
		err := executeRead(ctx, conn, operation{Capability: "catalog", Name: "read session catalog", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewGetCatalogRequest(base, session, &params)
		}, Policy: readRecovery}, func(data []byte) error {
			return decodeRequired(data, &catalog)
		})
		if err != nil {
			return CapabilityCatalog{}, err
		}
		if err := state.validatePage(catalog, &result); err != nil {
			return CapabilityCatalog{}, err
		}
		if withDiscovery {
			state.mergeDiscovery(catalog, &result)
		}
		if err := state.mergeCommandsAndPages(catalog, &result); err != nil {
			return CapabilityCatalog{}, err
		}
		next, ok := state.nextToken(catalog)
		if !ok {
			break
		}
		params.Next = new(next)
	}
	return result, nil
}

type catalogPageState struct {
	withDiscovery  bool
	first          bool
	loadedSeen     bool
	loadedRevision *string
	seenCandidates map[string]bool
	seenCommands   map[string]bool
	seenTokens     map[string]bool
	pending        []string
}

func (s *catalogPageState) validatePage(catalog protocol.Catalog, result *CapabilityCatalog) error {
	if catalog.Loaded.Commands == nil || (catalog.Discovery == nil) != (catalog.DiscoveryFailure != nil) {
		return fieldError("catalog")
	}
	if err := s.validateDiscovery(catalog, result); err != nil {
		return err
	}
	return s.validateLoadedRevision(catalog.Loaded.Revision)
}

func (s *catalogPageState) validateDiscovery(catalog protocol.Catalog, result *CapabilityCatalog) error {
	if catalog.DiscoveryFailure != nil {
		if catalog.DiscoveryFailure.Code == "" || catalog.DiscoveryFailure.Detail == "" {
			return fieldError("catalog discovery failure")
		}
		if s.withDiscovery || catalog.Loaded.Revision == nil {
			return &CatalogDiscoveryError{Code: catalog.DiscoveryFailure.Code, Detail: catalog.DiscoveryFailure.Detail}
		}
	}
	if !s.withDiscovery {
		return nil
	}
	if catalog.Discovery.Revision == "" || catalog.Discovery.Candidates == nil {
		return fieldError("catalog discovery")
	}
	if s.first {
		result.Workspace, result.Revision = catalog.Discovery.Workspace, catalog.Discovery.Revision
		s.first = false
		return nil
	}
	if result.Revision != catalog.Discovery.Revision {
		return &APIError{StatusCode: 409, Code: "catalog_changed", Message: "the catalog changed during paging; refresh it"}
	}
	return nil
}

func (s *catalogPageState) validateLoadedRevision(revision *string) error {
	if !s.loadedSeen {
		s.loadedRevision, s.loadedSeen = revision, true
		return nil
	}
	if (s.loadedRevision == nil) != (revision == nil) || value(s.loadedRevision) != value(revision) {
		return fieldError("loaded catalog revision")
	}
	return nil
}

func (s *catalogPageState) mergeDiscovery(catalog protocol.Catalog, result *CapabilityCatalog) {
	for _, candidate := range catalog.Discovery.Candidates {
		if s.seenCandidates[candidate.ID] {
			continue
		}
		s.seenCandidates[candidate.ID] = true
		description := candidate.Description
		item := CatalogCandidate{ID: candidate.ID, Kind: catalogKind(candidate.Kind), Title: candidate.Title, Source: candidate.Source, Description: &description, ResolvedSource: candidate.ResolvedSource, PreferenceKey: candidate.PreferenceKey, Diagnostic: nil, ShadowedBy: candidate.ShadowedBy, GlobalPreference: candidate.GlobalPreference, SessionOverride: candidate.SessionOverride, Valid: candidate.Valid, EffectiveEnabled: candidate.EffectiveEnabled, Eligible: candidate.Eligible, Quarantined: candidate.Quarantined, Dependencies: candidate.Dependencies, Extension: candidate.Extension}
		if candidate.Diagnostic != nil {
			detail := candidate.Diagnostic.Detail
			item.Diagnostic = &detail
		}
		if candidate.Kind == "extension" {
			result.Extensions[candidate.ID] = candidate.EffectiveEnabled
		}
		result.Candidates = append(result.Candidates, item)
	}
	for _, reason := range catalog.Discovery.Diagnostics {
		result.Diagnostics = append(result.Diagnostics, reason.Detail)
	}
}

func (s *catalogPageState) mergeCommandsAndPages(catalog protocol.Catalog, result *CapabilityCatalog) error {
	commands := make([]SessionCommand, 0, len(catalog.Loaded.Commands)+len(catalog.NativeCommands))
	if catalog.Loaded.Revision == nil {
		for _, declared := range catalog.NativeCommands {
			command, err := decodeSessionCommand(declared)
			if err != nil {
				return err
			}
			commands = append(commands, command)
		}
	}
	for _, raw := range catalog.Loaded.Commands {
		command, err := decodeSessionCommand(raw)
		if err != nil {
			return err
		}
		commands = append(commands, command)
	}
	for _, command := range commands {
		if !s.seenCommands[command.ID] {
			s.seenCommands[command.ID] = true
			result.Commands = append(result.Commands, command)
		}
	}
	for _, page := range catalog.Pages {
		converted, err := pageValue(page)
		if err != nil {
			return err
		}
		result.Pages = append(result.Pages, converted)
	}
	return nil
}

func (s *catalogPageState) nextToken(catalog protocol.Catalog) (string, bool) {
	nextPages := []*string{catalog.Loaded.Next}
	if s.withDiscovery {
		nextPages = append(nextPages, catalog.Discovery.Next)
	}
	for _, next := range nextPages {
		if next != nil && !s.seenTokens[*next] {
			s.seenTokens[*next] = true
			s.pending = append(s.pending, *next)
		}
	}
	if len(s.pending) == 0 {
		return "", false
	}
	token := s.pending[0]
	s.pending = s.pending[1:]
	return token, true
}

func SetCatalogCapability(ctx context.Context, conn *Connection, session string, request CatalogCapabilityRequest) (ReloadResult, error) {
	return setSelection(ctx, conn, session, request.Kind, request.ID, request.Revision, request.Scope, request.ETag, request.Enabled)
}

func catalogKind(kind string) string {
	switch kind {
	case "extension":
		return "extensions"
	case "skill":
		return "skills"
	case "instruction":
		return "instructions"
	}
	return kind
}
