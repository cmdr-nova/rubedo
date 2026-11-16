package acp

import (
	"encoding/json"
	"path/filepath"

	"albedo/cli/internal/daemon/protocol"
)

type setupParams struct {
	cwd        string
	sessionID  string
	mcpServers []json.RawMessage
}

// parseSetup validates the shared shape of the session lifecycle requests.
func parseSetup(message request) (setupParams, *rpcError) {
	var raw struct {
		Cwd        string            `json:"cwd"`
		SessionID  string            `json:"sessionId"`
		MCPServers []json.RawMessage `json:"mcpServers"`
	}
	if decodeParams(message.Params, &raw) != nil || !filepath.IsAbs(raw.Cwd) {
		return setupParams{}, problem(-32602, "invalid_params", "cwd must be absolute")
	}
	if message.Method != "session/new" && !fullID(raw.SessionID) {
		return setupParams{}, problem(-32602, "invalid_params", "A full session ID is required")
	}
	return setupParams{cwd: raw.Cwd, sessionID: raw.SessionID, mcpServers: raw.MCPServers}, nil
}

// decodeMCPServers accepts only the stdio shape Albedo can attach.
func decodeMCPServers(raw []json.RawMessage) ([]protocol.ACPMCPServer, *rpcError) {
	servers := make([]protocol.ACPMCPServer, 0, len(raw))
	for _, item := range raw {
		var fields map[string]json.RawMessage
		var server protocol.ACPMCPServer
		if json.Unmarshal(item, &fields) != nil || fields["type"] != nil ||
			json.Unmarshal(item, &server) != nil || server.Name == "" ||
			!filepath.IsAbs(server.Command) || fields["args"] == nil || fields["env"] == nil {
			return nil, problem(-32602, "invalid_params", "Only valid stdio MCP servers are supported")
		}
		if server.Args == nil {
			server.Args = []string{}
		}
		if server.Env == nil {
			server.Env = []protocol.ACPEnvVariable{}
		}
		servers = append(servers, server)
	}
	return servers, nil
}
