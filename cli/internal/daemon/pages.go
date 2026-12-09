package daemon

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"

	"albedo/cli/internal/daemon/protocol"
)

type PageTone string

const (
	TonePlain   PageTone = "plain"
	ToneActive  PageTone = "active"
	ToneWarning PageTone = "warning"
	ToneMuted   PageTone = "muted"
)

type PageRow struct {
	ID, Text, Badge, Detail string
	Tone                    PageTone
	wire                    protocol.PageRow
}
type PageAction struct {
	ID, Key, Label, Confirmation string
	Row, Confirm                 bool
	Fields                       []protocol.FormField
	Operation                    protocol.ActionOperation
}
type PageGlance struct {
	Title string
	Rows  []PageRow
	URL   string
}
type PageDocument struct {
	Glance                *PageGlance
	Title, Summary, Empty string
	Rows                  []PageRow
	Actions               []PageAction
	Session               *Session
	read                  *pageRead
}
type pageRead struct {
	Name, Description string
	Operation         protocol.ActionOperation
	Row               *PageRow
	Form              map[string]json.RawMessage
}
type FormField = protocol.FormField

func pageRowValue(row protocol.PageRow) PageRow {
	return PageRow{ID: row.ID, Text: row.Text, Badge: value(row.Badge), Tone: PageTone(row.Tone), Detail: value(row.Detail), wire: row}
}

func glanceValue(glance protocol.Glance) *PageGlance {
	result := &PageGlance{Title: glance.Title, URL: glance.URL}
	for _, row := range glance.Rows {
		result.Rows = append(result.Rows, pageRowValue(row))
	}
	return result
}

func pageValue(wire protocol.PageDescriptor) (*PageDocument, error) {
	if wire.Title == "" || wire.Rows == nil || wire.Actions == nil {
		return nil, fieldError("page descriptor")
	}
	result := &PageDocument{Title: wire.Title, Summary: wire.Summary, Empty: wire.EmptyState, Rows: []PageRow{}, Actions: []PageAction{}}
	for _, row := range wire.Rows {
		result.Rows = append(result.Rows, pageRowValue(row))
	}
	for _, action := range wire.Actions {
		converted, err := pageActionValue(action)
		if err != nil {
			return nil, err
		}
		result.Actions = append(result.Actions, converted)
	}
	if wire.Glance != nil {
		result.Glance = glanceValue(*wire.Glance)
	}
	return result, nil
}

func pageActionValue(action protocol.PageAction) (PageAction, error) {
	if action.ID == "" || action.Operation.PathTemplate == "" {
		return PageAction{}, fieldError("page action")
	}
	usesRow, err := actionBindingsUseRow(action.Operation)
	if err != nil {
		return PageAction{}, err
	}
	for _, field := range action.Fields {
		if field.DefaultBinding != nil && field.DefaultBinding.Source == "row" {
			usesRow = true
		}
	}
	return PageAction{
		ID:           action.ID,
		Key:          value(action.KeyboardHint),
		Label:        action.Label,
		Confirmation: value(action.Confirmation),
		Confirm:      action.Confirmation != nil,
		Row:          usesRow,
		Fields:       action.Fields,
		Operation:    action.Operation,
	}, nil
}

func actionBindingsUseRow(op protocol.ActionOperation) (bool, error) {
	usesRow := false
	bindingGroups := []map[string]protocol.Binding{op.Body, op.Query, op.Path, op.Headers}
	for _, bindings := range bindingGroups {
		for _, raw := range bindings {
			var binding struct {
				Source string `json:"source"`
			}
			if err := json.Unmarshal(raw, &binding); err != nil {
				return false, fieldError("page action binding")
			}
			if binding.Source == "row" {
				usesRow = true
			}
		}
	}
	return usesRow, nil
}

func decodePageDocument(data []byte) (*PageDocument, error) {
	envelope, err := object(data)
	if err != nil {
		return nil, err
	}
	page, ok := envelope["page"]
	if !ok {
		return nil, fieldError("page")
	}
	var document protocol.PageDescriptor
	if err := decodeRequired(page, &document); err != nil {
		return nil, err
	}
	return pageValue(document)
}

func readResultPage(data []byte, name, description string) (*PageDocument, error) {
	result, err := dynamicValue(data)
	if err != nil {
		return nil, err
	}
	if object, ok := result.(map[string]any); ok {
		if _, described := object["page"]; described {
			return decodePageDocument(data)
		}
	}
	formatted, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return nil, err
	}
	rows := []PageRow{{ID: "result", Text: "Result", Detail: string(formatted), Tone: TonePlain}}
	if object, ok := result.(map[string]any); ok {
		if message, ok := object["message"].(string); ok && message != "" {
			summary, _, _ := strings.Cut(message, "\n")
			rows = append([]PageRow{{ID: "message", Text: summary, Detail: message, Tone: TonePlain}}, rows...)
		}
	}
	return &PageDocument{Title: name, Summary: description, Rows: rows, Actions: []PageAction{}}, nil
}

func dynamicValue(data []byte) (any, error) {
	if !json.Valid(data) {
		return nil, fieldError("JSON value")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var result any
	err := decoder.Decode(&result)
	return result, err
}

func actionFieldValue(field protocol.FormField, text string) (json.RawMessage, error) {
	if field.Type == "hidden" {
		if err := validateFormValue(field, field.Default); err != nil {
			return nil, err
		}
		return field.Default, nil
	}
	if text == "" {
		return emptyActionFieldValue(field)
	}
	return parseActionFieldByType(field, text)
}

func emptyActionFieldValue(field protocol.FormField) (json.RawMessage, error) {
	hasDefault := field.Default != nil && string(field.Default) != "null"
	if field.Type != "text" && field.Type != "secret" && hasDefault {
		if err := validateFormValue(field, field.Default); err != nil {
			return nil, err
		}
		return field.Default, nil
	}
	if !field.Required && !hasDefault {
		return nil, nil
	}
	if field.Required {
		return nil, fmt.Errorf("%s is required", field.Label)
	}
	return parseActionFieldByType(field, "")
}

func parseActionFieldByType(field protocol.FormField, text string) (json.RawMessage, error) {
	switch field.Type {
	case "text", "secret":
		data, err := json.Marshal(text)
		return data, err
	case "choice":
		return parseChoiceField(field, text)
	case "boolean":
		if text == "true" || text == "false" {
			return json.RawMessage(text), nil
		}
	case "integer":
		return parseIntegerField(field, text)
	case "hidden":
		return field.Default, nil
	}
	return nil, fmt.Errorf("invalid %s value", field.Label)
}

func parseChoiceField(field protocol.FormField, text string) (json.RawMessage, error) {
	for _, choice := range field.Choices {
		if choice.Label == text || string(choice.Value) == text {
			return choice.Value, nil
		}
	}
	return nil, fmt.Errorf("choose one of the values for %s", field.Label)
}

func parseIntegerField(field protocol.FormField, text string) (json.RawMessage, error) {
	var number int64
	if json.Unmarshal([]byte(text), &number) != nil {
		return nil, fmt.Errorf("invalid %s value", field.Label)
	}
	if (field.Minimum != nil && float64(number) < *field.Minimum) || (field.Maximum != nil && float64(number) > *field.Maximum) {
		return nil, fmt.Errorf("%s is outside its permitted range", field.Label)
	}
	return json.RawMessage(text), nil
}

// ParseActionField keeps values typed while the terminal edits their text representation.
func ParseActionField(field FormField, text string) (json.RawMessage, error) {
	return actionFieldValue(field, text)
}

// ResolveFormField applies only the descriptor's explicit displayed-value binding.
func ResolveFormField(field FormField, row *PageRow, session *Session) (FormField, error) {
	if field.DefaultBinding == nil {
		return field, nil
	}
	if field.DefaultBinding.Source != "row" && field.DefaultBinding.Source != "session" {
		return field, fmt.Errorf("invalid displayed default source for %s", field.Label)
	}
	var rowData, sessionData json.RawMessage
	if row != nil {
		var err error
		if rowData, err = json.Marshal(row.wire); err != nil {
			return field, err
		}
	}
	if session != nil {
		var err error
		if sessionData, err = json.Marshal(session.wire); err != nil {
			return field, err
		}
	}
	binding, err := json.Marshal(field.DefaultBinding)
	if err != nil {
		return field, err
	}
	resolved, err := resolveBinding(binding, rowData, nil, sessionData)
	if err != nil {
		return field, err
	}
	if err := validateFormValue(field, resolved); err != nil {
		return field, err
	}
	field.Default = resolved
	return field, nil
}

func validateFormValue(field FormField, raw json.RawMessage) error {
	var valid bool
	switch field.Type {
	case "hidden":
		valid = json.Valid(raw)
	case "text", "secret":
		valid = validFormScalar[string](raw)
	case "boolean":
		valid = validFormScalar[bool](raw)
	case "integer":
		valid = validFormInteger(field, raw)
	case "choice":
		valid = validFormChoice(field, raw)
	}
	if !valid {
		return fmt.Errorf("invalid displayed default for %s", field.Label)
	}
	return nil
}

func validFormScalar[T any](raw json.RawMessage) bool {
	if string(raw) == "null" {
		return false
	}
	var parsed T
	return json.Unmarshal(raw, &parsed) == nil
}

func validFormInteger(field FormField, raw json.RawMessage) bool {
	if string(raw) == "null" {
		return false
	}
	var number int64
	if json.Unmarshal(raw, &number) != nil {
		return false
	}
	if field.Minimum != nil && float64(number) < *field.Minimum {
		return false
	}
	return field.Maximum == nil || float64(number) <= *field.Maximum
}

func validFormChoice(field FormField, raw json.RawMessage) bool {
	received, err := dynamicValue(raw)
	if err != nil {
		return false
	}
	for _, choice := range field.Choices {
		candidate, err := dynamicValue(choice.Value)
		if err == nil && reflect.DeepEqual(received, candidate) {
			return true
		}
	}
	return false
}

func FormChoiceDefault(field FormField) int {
	wanted, err := dynamicValue(field.Default)
	if err != nil {
		return 0
	}
	if field.Type == "boolean" {
		if flag, ok := wanted.(bool); ok && flag {
			return 1
		}
		return 0
	}
	for index, choice := range field.Choices {
		candidate, err := dynamicValue(choice.Value)
		if err == nil && reflect.DeepEqual(wanted, candidate) {
			return index
		}
	}
	return 0
}
