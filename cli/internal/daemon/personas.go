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
type personaList = protocol.PersonaPage
type personaImport = protocol.PersonaImport

func personaScope(workspace string) string { return "?workspace=" + url.QueryEscape(workspace) }
func personaPath(workspace string) string {
	return "/extensions/personas/items" + personaScope(workspace)
}
func personaItemPath(workspace, id string) string {
	return "/extensions/personas/items/" + url.PathEscape(id) + personaScope(workspace)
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
	op := operation{Name: "export persona", Method: http.MethodGet, Path: "/extensions/personas/items/" + url.PathEscape(id) + "/export" + personaScope(workspace), Policy: readRecovery}
	err := executeRead(ctx, conn, op, func(data []byte) error { return decodeRequired(data, &result) })
	return result, err
}
func ImportPersona(ctx context.Context, conn *Connection, workspace, path, etag string) (PersonaDefinition, string, error) {
	var result PersonaDefinition
	var nextETag string
	headers := make(http.Header)
	if etag == "" {
		headers.Set("If-None-Match", "*")
	} else {
		headers.Set("If-Match", etag)
	}
	op := operation{Name: "import persona", Method: http.MethodPost, Path: "/extensions/personas/import", Body: personaImport{Workspace: workspace, Path: path}, Headers: headers, Validator: &nextETag, Policy: noRecovery}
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
