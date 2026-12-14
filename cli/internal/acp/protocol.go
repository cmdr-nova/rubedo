package acp

import (
	"bytes"
	"encoding/json"
	"errors"
	"unicode/utf8"

	sdk "github.com/coder/acp-go-sdk"
)

type method string

const (
	methodInitialize   method = sdk.AgentMethodInitialize
	methodAuthenticate method = sdk.AgentMethodAuthenticate
	methodPrompt       method = sdk.AgentMethodSessionPrompt
	methodCancel       method = sdk.AgentMethodSessionCancel
	methodList         method = sdk.AgentMethodSessionList
	methodNew          method = sdk.AgentMethodSessionNew
	methodResume       method = sdk.AgentMethodSessionResume
	methodLoad         method = sdk.AgentMethodSessionLoad
	methodClose        method = sdk.AgentMethodSessionClose
	methodDelete       method = sdk.AgentMethodSessionDelete
	methodConfig       method = sdk.AgentMethodSessionSetConfigOption
)

type rpcError struct {
	Data    map[string]any `json:"data,omitempty"`
	Message string         `json:"message"`
	Code    int            `json:"code"`
}

func (e *rpcError) Error() string { return e.Message }

func problem(code int, reason, message string) *rpcError {
	return &rpcError{Code: code, Message: message, Data: map[string]any{"reason": reason}}
}

type request struct {
	Result  json.RawMessage `json:"result"`
	Error   json.RawMessage `json:"error"`
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  method          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

func parse(line []byte) (request, *rpcError) {
	var message request
	if !utf8.Valid(line) || !json.Valid(line) {
		return message, problem(-32700, "parse_error", "Malformed JSON")
	}
	if json.Unmarshal(line, &message) != nil || message.JSONRPC != "2.0" {
		return request{}, problem(-32600, "invalid_request", "Invalid JSON-RPC request")
	}
	if message.Method == "" {
		if message.ID == nil || (message.Result == nil) == (message.Error == nil) {
			return request{}, problem(-32600, "invalid_request", "Invalid JSON-RPC response")
		}
		return message, nil
	}
	if message.ID != nil {
		var value any
		decoder := json.NewDecoder(bytes.NewReader(message.ID))
		decoder.UseNumber()
		if decoder.Decode(&value) != nil {
			return request{}, problem(-32600, "invalid_request", "Invalid request id")
		}
		switch value.(type) {
		case string, json.Number:
		default:
			return request{}, problem(-32600, "invalid_request", "Invalid request id")
		}
	}
	if len(message.Params) > 0 && message.Params[0] != '{' {
		return message, problem(-32602, "invalid_params", "Parameters must be an object")
	}
	return message, nil
}

func initialize(version string) sdk.InitializeResponse {
	return sdk.InitializeResponse{
		ProtocolVersion: sdk.ProtocolVersionNumber,
		AgentCapabilities: sdk.AgentCapabilities{
			LoadSession: true, PromptCapabilities: sdk.PromptCapabilities{Image: true, EmbeddedContext: true},
			McpCapabilities: sdk.McpCapabilities{Http: true},
			SessionCapabilities: sdk.SessionCapabilities{
				Resume: &sdk.SessionResumeCapabilities{},
				List:   &sdk.SessionListCapabilities{},
				Close:  &sdk.SessionCloseCapabilities{},
				Delete: &sdk.SessionDeleteCapabilities{},
			},
		},
		AuthMethods: []sdk.AuthMethod{},
		AgentInfo:   &sdk.Implementation{Name: "albedo", Title: new("albedo"), Version: version},
	}
}

type clientCapabilities struct {
	compaction bool
	notices    bool
	plan       bool
}

func decodeClientCapabilities(params json.RawMessage) clientCapabilities {
	var payload struct {
		ClientCapabilities struct {
			Plan    json.RawMessage `json:"plan"`
			Session struct {
				Compaction json.RawMessage `json:"compaction"`
				Notices    json.RawMessage `json:"notices"`
			} `json:"session"`
		} `json:"clientCapabilities"`
	}
	if json.Unmarshal(params, &payload) != nil {
		return clientCapabilities{}
	}
	session := payload.ClientCapabilities.Session
	return clientCapabilities{
		plan:       advertised(payload.ClientCapabilities.Plan),
		compaction: advertised(session.Compaction),
		notices:    advertised(session.Notices),
	}
}

// advertised is whether a capability is given as an object.
func advertised(capability json.RawMessage) bool {
	return len(capability) > 0 && capability[0] == '{'
}

func decodeParams(raw json.RawMessage, target any) error {
	if len(raw) == 0 || string(raw) == "null" {
		return errors.New("missing parameters")
	}
	return json.Unmarshal(raw, target)
}
