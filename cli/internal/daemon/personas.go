package daemon

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"strings"

	"albedo/cli/internal/daemon/protocol"
)

type Persona = protocol.PersonaMetadata
type PersonaDefinition = protocol.PersonaDefinition
type PersonaExport = protocol.PersonaExport
type PersonaWrite = protocol.PersonaWrite
type personaList = protocol.PersonaPage
type personaImport = protocol.PersonaImport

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

func SelectSessionPersona(ctx context.Context, conn *Connection, session Session, id string, applyDefaults bool) (Session, error) {
	var selected any
	if id != "" {
		selected = id
	}
	saved, err := patchSession(ctx, conn, session.ID, session.ETag, map[string]any{"persona": selected, "apply_persona_defaults": applyDefaults})
	if err != nil {
		return Session{}, err
	}
	session.wire.ConfigurationResource = protocol.SessionConfigurationResource{URL: session.wire.ConfigurationResource.URL, ETag: saved.ETag, Value: saved.Value}
	session.wire.Persona = saved.Value.Persona
	session.wire.ProviderProfile = saved.Value.ProviderProfile
	session.wire.Model = saved.Value.Model
	session.wire.Effort = saved.Value.Effort
	session.wire.Fast = saved.Value.Fast
	session.wire.CyberAccess = saved.Value.CyberAccess
	return sessionValue(session.wire), nil
}
