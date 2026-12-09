package daemon

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"path"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/daemon/protocol"

	"github.com/google/jsonschema-go/jsonschema"
)

type PageActionRequest struct {
	Action  PageAction
	Row     *PageRow
	Form    map[string]json.RawMessage
	Session *Session
}

func LoadPage(ctx context.Context, conn *Connection, session, command string) (*PageDocument, error) {
	snapshot, err := GetSession(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	if command == "/ttl" || command == "/requests" {
		return loadPlatformInspector(ctx, conn, snapshot, command)
	}
	if command == "/links" {
		command = "/link"
	}
	commands, err := ListSessionCommands(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	for _, declared := range commands {
		if declared.Name != command || declared.Delivery != "read" {
			continue
		}
		payload, err := executeBoundOperation(ctx, conn, declared.Operation, nil, map[string]json.RawMessage{}, &snapshot)
		if err != nil {
			return nil, err
		}
		doc, err := readResultPage(payload, declared.Name, declared.Description)
		if err == nil {
			doc.Session = &snapshot
			doc.read = &pageRead{Name: declared.Name, Description: declared.Description, Operation: declared.Operation, Form: map[string]json.RawMessage{}}
		}
		return doc, err
	}
	return nil, fmt.Errorf("no declared page for %s", command)
}

func RefreshPage(ctx context.Context, conn *Connection, session, command string, previous *PageDocument) (*PageDocument, error) {
	if previous == nil || previous.read == nil {
		return LoadPage(ctx, conn, session, command)
	}
	snapshot, err := GetSession(ctx, conn, session)
	if err != nil {
		return nil, err
	}
	read := previous.read
	payload, err := executeBoundOperation(ctx, conn, read.Operation, read.Row, read.Form, &snapshot)
	if err != nil {
		return nil, err
	}
	doc, err := readResultPage(payload, read.Name, read.Description)
	if err == nil {
		doc.Session, doc.read = &snapshot, read
	}
	return doc, err
}

func ExecutePageAction(ctx context.Context, conn *Connection, request PageActionRequest) (CommandResult, error) {
	form := request.Form
	if form == nil {
		form = map[string]json.RawMessage{}
	}
	payload, err := executeBoundOperation(ctx, conn, request.Action.Operation, request.Row, form, request.Session)
	if err != nil {
		return CommandResult{}, err
	}
	if request.Action.Operation.Method == http.MethodGet {
		doc, err := readResultPage(payload, request.Action.Label, "")
		if err != nil {
			return CommandResult{}, err
		}
		doc.Session = request.Session
		var row *PageRow
		if request.Row != nil {
			captured := *request.Row
			row = &captured
		}
		doc.read = &pageRead{Name: request.Action.Label, Operation: request.Action.Operation, Row: row, Form: maps.Clone(form)}
		return CommandResult{Result: payload, Page: doc}, nil
	}
	return extensionResult(payload), nil
}

func executeBoundOperation(ctx context.Context, conn *Connection, declared protocol.ActionOperation, row *PageRow, form map[string]json.RawMessage, session *Session) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	resolve, err := actionBindingResolver(row, form, session)
	if err != nil {
		return nil, err
	}
	route, err := resolveActionRoute(declared, resolve)
	if err != nil {
		return nil, err
	}
	method := declared.Method
	statuses, err := actionSuccessStatuses(declared, method, route, session)
	if err != nil {
		return nil, err
	}
	query, headers, err := buildActionQueryAndHeaders(declared, method, resolve)
	if err != nil {
		return nil, err
	}
	var body any
	if actionNeedsBody(declared, method) {
		body, err = buildActionBody(declared, resolve)
		if err != nil {
			return nil, err
		}
	}
	if encoded := query.Encode(); encoded != "" {
		route += "?" + encoded
	}
	target := extensionAcknowledgmentTarget(declared.OperationID)
	var resultSchema *jsonschema.Resolved
	if hasActionResultSchema(declared, method, target) {
		resultSchema, err = compileActionResultSchema(declared.ResultSchema)
		if err != nil {
			return nil, err
		}
	}
	op := operation{
		Name:    "invoke " + declared.OperationID,
		Method:  method,
		Path:    route,
		Headers: headers,
		Body:    body,
		Policy:  actionRetryPolicy(method),
	}
	if method == http.MethodGet {
		return requestBytes(ctx, conn, op, responseLimits{successStatuses: statuses, bodyBytes: 1048576, errorBytes: 65536})
	}
	return executeBoundMutation(ctx, conn, op, statuses, resultSchema, target)
}

func actionNeedsBody(declared protocol.ActionOperation, method string) bool {
	// GET and DELETE take a body only when the action declares one.
	return (method != http.MethodGet && method != http.MethodDelete) || len(declared.Body) > 0
}

func actionRetryPolicy(method string) retryPolicy {
	if method == http.MethodGet {
		return readRecovery
	}
	return noRecovery
}

func hasActionResultSchema(declared protocol.ActionOperation, method string, target any) bool {
	if target != nil || method == http.MethodGet || len(declared.ResultSchema) == 0 {
		return false
	}
	return string(bytes.TrimSpace(declared.ResultSchema)) != "{}"
}

func actionBindingResolver(row *PageRow, form map[string]json.RawMessage, session *Session) (func(protocol.Binding) (json.RawMessage, error), error) {
	var rowData, sessionData json.RawMessage
	if row != nil {
		var err error
		if rowData, err = json.Marshal(row.wire); err != nil {
			return nil, err
		}
	}
	if session != nil {
		var err error
		if sessionData, err = json.Marshal(session.wire); err != nil {
			return nil, err
		}
	}
	formData, err := json.Marshal(form)
	if err != nil {
		return nil, err
	}
	return func(raw protocol.Binding) (json.RawMessage, error) {
		return resolveBinding(raw, rowData, formData, sessionData)
	}, nil
}

func resolveActionRoute(declared protocol.ActionOperation, resolve func(protocol.Binding) (json.RawMessage, error)) (string, error) {
	template := declared.PathTemplate
	if !strings.HasPrefix(template, "/") || strings.HasPrefix(template, "//") || strings.ContainsAny(template, "?#\\") || path.Clean(template) != template {
		return "", errors.New("unsafe declared action path")
	}
	route := template
	for name, binding := range declared.Path {
		resolved, err := resolve(binding)
		if err != nil {
			return "", err
		}
		text, err := bindingText(resolved)
		if err != nil {
			return "", err
		}
		if text == "" || text == "." || text == ".." || strings.ContainsAny(text, "/\\") {
			return "", errors.New("unsafe path binding")
		}
		route = strings.ReplaceAll(route, "{"+name+"}", url.PathEscape(text))
	}
	if strings.ContainsAny(route, "{}") {
		return "", errors.New("unresolved action path")
	}
	return route, nil
}

func actionSuccessStatuses(declared protocol.ActionOperation, method, route string, session *Session) ([]int, error) {
	if !isAllowedActionRoute(method, route, session) {
		return nil, errors.New("a page cannot edit platform credentials, defaults, or daemon lifecycle")
	}
	if !isSupportedActionMethod(method) {
		return nil, errors.New("unsupported declared action method")
	}
	return declaredSuccessStatuses(declared, method)
}

func isAllowedActionRoute(method, route string, session *Session) bool {
	if strings.HasPrefix(route, "/extensions/") || method == http.MethodGet {
		return true
	}
	if session == nil || session.ID == "" {
		return false
	}
	// Native fast-mode and title-generation edits are scoped to the captured session, not arbitrary platform writes.
	sessionPrefix := "/sessions/" + url.PathEscape(session.ID)
	if method == http.MethodPatch && route == sessionPrefix+"/fast-mode" {
		return true
	}
	return method == http.MethodPost && route == sessionPrefix+"/title-generation"
}

func isSupportedActionMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodPut, http.MethodPost, http.MethodPatch, http.MethodDelete:
		return true
	default:
		return false
	}
}

func declaredSuccessStatuses(declared protocol.ActionOperation, method string) ([]int, error) {
	if declared.SuccessStatus != nil {
		status := int(*declared.SuccessStatus)
		if (status != http.StatusOK && status != http.StatusCreated) || (method == http.MethodGet && status != http.StatusOK) {
			return nil, errors.New("unsupported declared success status")
		}
		return []int{status}, nil
	}
	if method == http.MethodGet {
		return []int{http.StatusOK}, nil
	}
	return []int{http.StatusOK, http.StatusCreated}, nil
}

func buildActionQueryAndHeaders(declared protocol.ActionOperation, method string, resolve func(protocol.Binding) (json.RawMessage, error)) (url.Values, http.Header, error) {
	query := url.Values{}
	for name, binding := range declared.Query {
		resolved, err := resolve(binding)
		if err != nil {
			if _, optional := errors.AsType[*missingFormBindingError](err); optional {
				continue
			}
			return nil, nil, err
		}
		text, err := bindingText(resolved)
		if err != nil {
			return nil, nil, err
		}
		query.Set(name, text)
	}
	headers := http.Header{}
	for name, binding := range declared.Headers {
		if !strings.EqualFold(name, "If-Match") {
			return nil, nil, errors.New("declared actions may only bind If-Match")
		}
		resolved, err := resolve(binding)
		if err != nil {
			return nil, nil, err
		}
		text, err := bindingText(resolved)
		if err != nil {
			return nil, nil, err
		}
		if text == "" {
			return nil, nil, errors.New("the displayed resource has no validator")
		}
		headers.Set("If-Match", text)
	}
	if method == http.MethodPatch {
		headers.Set("Content-Type", "application/merge-patch+json")
	}
	return query, headers, nil
}

func buildActionBody(declared protocol.ActionOperation, resolve func(protocol.Binding) (json.RawMessage, error)) (map[string]any, error) {
	if err := validateBodyBindings(declared.Body); err != nil {
		return nil, err
	}
	fields := map[string]any{}
	for pointer, binding := range declared.Body {
		resolved, err := resolve(binding)
		if err != nil {
			if _, optional := errors.AsType[*missingFormBindingError](err); optional {
				continue
			}
			return nil, err
		}
		field, err := dynamicValue(resolved)
		if err != nil {
			return nil, err
		}
		if err := setBodyPointer(fields, pointer, field); err != nil {
			return nil, err
		}
	}
	return fields, nil
}

func compileActionResultSchema(raw json.RawMessage) (*jsonschema.Resolved, error) {
	var schema jsonschema.Schema
	if err := json.Unmarshal(raw, &schema); err != nil {
		return nil, fmt.Errorf("invalid declared result schema: %w", err)
	}
	resolved, err := schema.Resolve(&jsonschema.ResolveOptions{Loader: func(*url.URL) (*jsonschema.Schema, error) {
		return nil, errors.New("result schemas cannot retrieve external references")
	}})
	if err != nil {
		return nil, fmt.Errorf("invalid declared result schema: %w", err)
	}
	return resolved, nil
}

func executeBoundMutation(ctx context.Context, conn *Connection, op operation, statuses []int, resultSchema *jsonschema.Resolved, target any) ([]byte, error) {
	var payload []byte
	err := executeMutation(ctx, conn, op, statuses, func(data []byte, _ int) error {
		if resultSchema != nil {
			result, err := dynamicValue(data)
			if err != nil {
				return err
			}
			if err := resultSchema.Validate(result); err != nil {
				return fmt.Errorf("declared result schema: %w", err)
			}
		}
		if target != nil {
			if err := decodeRequired(data, target); err != nil {
				return err
			}
		} else if !json.Valid(data) {
			return fieldError("extension operation result")
		}
		payload = slices.Clone(data)
		return nil
	})
	return payload, err
}

func extensionResult(data []byte) CommandResult {
	result := CommandResult{Result: data, Message: "Saved."}
	var envelope struct {
		Message           string                        `json:"message"`
		Notification      *protocol.Notification        `json:"notification"`
		Page              *protocol.PageDescriptor      `json:"page"`
		Notifications     []protocol.TargetNotification `json:"notifications"`
		NotificationCount int64                         `json:"notification_count"`
		Truncated         bool                          `json:"truncated"`
	}
	if json.Unmarshal(data, &envelope) == nil {
		if envelope.Message != "" {
			result.Message = envelope.Message
		}
		if envelope.Notification != nil && envelope.Notification.State == "failed" {
			result.Message = "Saved; notification failed: " + value(envelope.Notification.Detail)
		}
		for _, target := range envelope.Notifications {
			if target.Notification.State == "failed" {
				if result.Message == "Saved." {
					result.Message = "Saved; notifications failed:"
				}
				result.Message += " " + target.SessionID + ": " + value(target.Notification.Detail)
			}
		}
		if envelope.Truncated {
			result.Message += fmt.Sprintf(" Notification results show %d of %d sessions.", len(envelope.Notifications), envelope.NotificationCount)
		}
		if envelope.Page != nil {
			result.Page, _ = pageValue(*envelope.Page)
		}
	}
	return result
}

// Built-in operations have typed contracts independent of their page layout.
// Additional extensions describe their own result schema in the catalog.
func extensionAcknowledgmentTarget(operationID string) any {
	switch operationID {
	case "mergeLinkGroups", "unlinkWorkspace":
		return new(protocol.LinkChange)
	case "deleteWork", "deletePaperclips", "deleteSchedule":
		return new(protocol.ExtensionDeletion)
	case "createWork", "patchWork":
		return new(protocol.WorkChange)
	case "createPaperclips", "patchPaperclips":
		return new(protocol.PaperclipChange)
	case "createSchedule", "patchSchedule":
		return new(protocol.ScheduleChange)
	default:
		return nil
	}
}
