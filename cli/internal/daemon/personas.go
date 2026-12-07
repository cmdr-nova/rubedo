package daemon

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"strings"

	"albedo/cli/internal/daemon/protocol"
)

type (
	Persona           = protocol.PersonaMetadata
	PersonaDefinition = protocol.PersonaDefinition
	PersonaExport     = protocol.PersonaExport
	PersonaWrite      = protocol.PersonaWrite
	personaList       = protocol.PersonaPage
	personaImport     = protocol.PersonaImport
)

func personaScope(workspace string) string { return "?workspace=" + url.QueryEscape(workspace) }
func personaPath(workspace string) string {
	return "/extensions/personas/items" + personaScope(workspace)
}

func personaItemPath(workspace, id string) string {
	return personaItemResource(id) + personaScope(workspace)
}

func personaItemResource(id string) string {
	return "/extensions/personas/items/" + url.PathEscape(id)
}

func ListPersonas(ctx context.Context, conn *Connection, workspace string) ([]Persona, error) {
	var result personaList
	err := executeRead(ctx, conn, operation{Name: "list personas", Method: http.MethodGet, Path: personaPath(workspace), Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result) })
	return result.Items, err
}

func GetPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var etag string
	op := operation{Name: "read persona", Method: http.MethodGet, Path: personaItemPath(workspace, id), Policy: readRecovery, Validator: &etag}
	err := executeRead(ctx, conn, op, func(data []byte) error { return decodeRequired(data, &result) })
	if err == nil && etag == "" {
		err = fieldError("persona ETag")
	}
	return result, etag, err
}

func ExportPersona(ctx context.Context, conn *Connection, workspace, id string) (PersonaExport, error) {
	var result PersonaExport
	op := operation{Name: "export persona", Method: http.MethodGet, Path: personaItemResource(id) + "/export" + personaScope(workspace), Policy: readRecovery}
	err := executeRead(ctx, conn, op, func(data []byte) error { return decodeRequired(data, &result) })
	return result, err
}

func personaWriteHeaders(etag string) http.Header {
	headers := make(http.Header)
	if etag == "" {
		headers.Set("If-None-Match", "*")
	} else {
		headers.Set("If-Match", etag)
	}
	return headers
}

// SavePersona creates an exact-scope persona or replaces the inspected revision.
// A failed save is never retried: the caller must reconcile the observed head.
func SavePersona(ctx context.Context, conn *Connection, workspace, id, etag string, draft PersonaWrite) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var nextETag string
	draft.Workspace = workspace
	if draft.Includes == nil {
		draft.Includes = []string{}
	}
	op := operation{Name: "save persona", Method: http.MethodPut, Path: personaItemResource(id), Body: draft, Headers: personaWriteHeaders(etag), Validator: &nextETag, Policy: noRecovery}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error {
		if strings.TrimSpace(nextETag) == "" {
			return fieldError("persona ETag")
		}
		return decodeRequired(data, &result)
	})
	return result, nextETag, err
}

func ImportPersona(ctx context.Context, conn *Connection, workspace, path, etag string) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var nextETag string
	op := operation{Name: "import persona", Method: http.MethodPost, Path: "/extensions/personas/import", Body: personaImport{Workspace: workspace, Path: path}, Headers: personaWriteHeaders(etag), Validator: &nextETag, Policy: noRecovery}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error { return decodeRequired(data, &result) })
	if err == nil && nextETag == "" {
		err = fieldError("persona ETag")
	}
	return result, nextETag, err
}

func ArchivePersona(ctx context.Context, conn *Connection, workspace, id, etag string) error {
	if strings.TrimSpace(etag) == "" {
		return fmt.Errorf("persona ETag is required")
	}
	headers := make(http.Header)
	headers.Set("If-Match", etag)
	op := operation{Name: "archive persona", Method: http.MethodDelete, Path: personaItemPath(workspace, id), Headers: headers, Policy: noRecovery}
	return executeMutation(ctx, conn, op, []int{http.StatusNoContent}, func(_ []byte, _ int) error { return nil })
}

type PersonaReloadResult protocol.PersonaReloadResult

func ReloadPersonas(ctx context.Context, conn *Connection, workspace string) (PersonaReloadResult, error) {
	var result protocol.PersonaReloadResult
	op := operation{Name: "reload persona files", Method: http.MethodPost, Path: "/extensions/personas/reload", Body: protocol.PersonaReloadRequest{Workspace: workspace}, Policy: noRecovery, Timeout: completedActionTimeout}
	err := executeMutation(ctx, conn, op, []int{http.StatusOK}, func(data []byte, _ int) error { return decodeRequired(data, &result) })
	return PersonaReloadResult(result), err
}

func (r PersonaReloadResult) Message() string {
	var message strings.Builder
	fmt.Fprintf(&message, "Personas: %d imported, %d unchanged, %d conflicts, %d errors.", len(r.Imported), len(r.Unchanged), len(r.Conflicts), len(r.Errors))
	for _, conflict := range r.Conflicts {
		scope := conflict.Workspace
		if scope == "" {
			scope = "global"
		}
		fmt.Fprintf(&message, "\n%s/%s: %s", scope, conflict.ID, conflict.Message)
	}
	for _, failure := range r.Errors {
		fmt.Fprintf(&message, "\n%s: %s", failure.Path, failure.Message)
	}
	return message.String()
}

// PersonaPrompts resolves a catalog definition at the human adapter boundary.
// Session configuration stores the resulting value and provenance, never a live
// catalog reference.
func PersonaPrompts(definition PersonaDefinition) protocol.PromptSet {
	var system *string
	if strings.TrimSpace(definition.Instructions) != "" {
		system = &definition.Instructions
	}
	var revision *int64
	if definition.Revision > 0 {
		revision = &definition.Revision
	}
	workspace := string(definition.Workspace)
	source := protocol.PromptSource{
		Name: definition.Name, Path: definition.Source,
		Workspace: &workspace,
		ID:        optionalText(string(definition.ID)), Revision: revision,
	}
	return protocol.PromptSet{
		System: system, Compaction: definition.Compaction,
		Sources: []protocol.PromptSource{source},
	}
}

type PersonaDefaults struct {
	ProviderProfile string
	Model           string
	Effort          string
}

// PersonaDefaultsFor resolves authored model defaults into the separate wire fields.
func PersonaDefaultsFor(definition PersonaDefinition) (PersonaDefaults, error) {
	defaults := PersonaDefaults{}
	if definition.Model != nil {
		if *definition.Model == "" {
			return PersonaDefaults{}, fmt.Errorf("persona model must not be empty")
		}
		if strings.Contains(*definition.Model, "/") {
			profile, model, _ := strings.Cut(*definition.Model, "/")
			if profile == "" || model == "" {
				return PersonaDefaults{}, fmt.Errorf("persona model %q must be provider/model", *definition.Model)
			}
			defaults.ProviderProfile = profile
			defaults.Model = model
		} else {
			defaults.Model = *definition.Model
		}
	}
	if definition.Effort != nil {
		defaults.Effort = *definition.Effort
	}
	return defaults, nil
}

// ApplyPersonaDefaults applies a selected human persona's defaults, unless the
// person explicitly chose a model; its effort default remains independent.
func ApplyPersonaDefaults(definition PersonaDefinition, request *CreateSessionRequest, explicitModel bool) error {
	if request == nil {
		return fmt.Errorf("persona defaults require a creation request")
	}
	if explicitModel {
		definition.Model = nil
	}
	defaults, err := PersonaDefaultsFor(definition)
	if err != nil {
		return err
	}
	if !explicitModel && defaults.Model != "" {
		request.Model = defaults.Model
		if defaults.ProviderProfile != "" {
			request.Provider = defaults.ProviderProfile
		}
	}
	if defaults.Effort != "" {
		request.Effort = defaults.Effort
	}
	return nil
}

func SelectSessionPersona(ctx context.Context, conn *Connection, session Session, id string, applyDefaults bool) (Session, error) {
	patch := map[string]any{"prompts": nil, "assistant_name": nil}
	if id != "" {
		definition, _, err := GetPersona(ctx, conn, session.Workspace, id)
		if err != nil {
			return Session{}, err
		}
		prompts := PersonaPrompts(definition)
		patch["prompts"] = prompts
		patch["assistant_name"] = definition.Name
		if applyDefaults {
			defaults, err := PersonaDefaultsFor(definition)
			if err != nil {
				return Session{}, err
			}
			if defaults.Model != "" {
				patch["model"] = defaults.Model
				if defaults.ProviderProfile != "" {
					patch["provider_profile"] = defaults.ProviderProfile
				}
			}
			if defaults.Effort != "" {
				patch["effort"] = defaults.Effort
			}
		}
	}
	saved, err := patchSession(ctx, conn, session.ID, session.ETag, patch)
	if err != nil {
		return Session{}, err
	}
	session.wire.ConfigurationResource = protocol.SessionConfigurationResource{URL: session.wire.ConfigurationResource.URL, ETag: saved.ETag, Value: saved.Value}
	session.wire.Prompts = saved.Value.Prompts
	session.wire.AssistantName = saved.Value.AssistantName
	session.wire.ProviderProfile = saved.Value.ProviderProfile
	session.wire.Model = saved.Value.Model
	session.wire.Effort = saved.Value.Effort
	session.wire.Fast = saved.Value.Fast
	session.wire.CyberAccess = saved.Value.CyberAccess
	return sessionValue(session.wire), nil
}
