package acp

import (
	"encoding/json"
	"fmt"
	"path/filepath"

	"albedo/cli/internal/daemon/protocol"
)

type setupParams struct {
	cwd        string
	sessionID  string
	mcpServers []json.RawMessage
}

func parseSetup(message request) (setupParams, *rpcError) {
	var raw struct {
		Cwd        string            `json:"cwd"`
		SessionID  string            `json:"sessionId"`
		MCPServers []json.RawMessage `json:"mcpServers"`
	}
	if decodeParams(message.Params, &raw) != nil || !filepath.IsAbs(raw.Cwd) {
		return setupParams{}, invalidParams("cwd must be absolute")
	}
	if message.Method != methodNew && !fullSessionID(raw.SessionID) {
		if raw.SessionID == "" {
			return setupParams{}, invalidParams("A session ID is required")
		}
		return setupParams{}, noSession(raw.SessionID)
	}
	return setupParams{cwd: raw.Cwd, sessionID: raw.SessionID, mcpServers: raw.MCPServers}, nil
}

func (a *adapter) decodeMCPServers(raw []json.RawMessage) ([]protocol.ACPMCPServer, *rpcError) {
	servers := make([]protocol.ACPMCPServer, 0, len(raw))
	names := make(map[string]bool, len(raw))
	for i, item := range raw {
		server, keep, refusal := a.decodeMCPServer(i, item, names)
		if refusal != nil {
			return nil, refusal
		}
		if keep {
			servers = append(servers, server)
		}
	}
	return servers, nil
}

func (a *adapter) decodeMCPServer(index int, item json.RawMessage, names map[string]bool) (protocol.ACPMCPServer, bool, *rpcError) {
	var fields map[string]json.RawMessage
	var name string
	if json.Unmarshal(item, &fields) != nil || json.Unmarshal(fields["name"], &name) != nil || name == "" {
		return protocol.ACPMCPServer{}, false, invalidParams(fmt.Sprintf("mcpServers[%d].name must be a non-empty string", index))
	}
	if names[name] {
		return protocol.ACPMCPServer{}, false, problem(-32602, "mcp_overlay_conflict", fmt.Sprintf("Duplicate editor MCP server %q", name))
	}
	names[name] = true
	transport, refusal := a.resolveMCPTransport(name, fields)
	if refusal != nil {
		return protocol.ACPMCPServer{}, false, refusal
	}
	switch transport {
	case "sse":
		a.note("skipping MCP server %q: unsupported sse transport", name)
		return protocol.ACPMCPServer{}, false, nil
	case "http":
		server, err := decodeHTTP(name, fields)
		return server, err == nil, err
	default:
		server, err := decodeStdio(name, fields)
		return server, err == nil, err
	}
}

func (a *adapter) resolveMCPTransport(name string, fields map[string]json.RawMessage) (string, *rpcError) {
	if a.v2 {
		var kind string
		if json.Unmarshal(fields["type"], &kind) != nil || (kind != "stdio" && kind != "http") {
			return "", invalidParams(fmt.Sprintf("MCP server %q has an unsupported transport", name))
		}
		// Optional collections have an empty default in v2.
		for _, key := range []string{"args", "env", "headers"} {
			if fields[key] == nil {
				fields[key] = json.RawMessage("[]")
			}
		}
	}
	kind, present := fields["type"]
	if !present {
		return "", nil
	}
	var transport string
	if json.Unmarshal(kind, &transport) != nil || (transport != "http" && transport != "sse" && (!a.v2 || transport != "stdio")) {
		return "", invalidParams(fmt.Sprintf("MCP server %q has an unrecognized type", name))
	}
	return transport, nil
}

func decodeStdio(name string, fields map[string]json.RawMessage) (protocol.ACPMCPServer, *rpcError) {
	server := protocol.ACPMCPServer{Name: name, Args: []string{}, Env: []protocol.ACPEnvVariable{}}
	invalid := func(reason string) (protocol.ACPMCPServer, *rpcError) {
		return protocol.ACPMCPServer{}, invalidParams(fmt.Sprintf("MCP server %q: %s", name, reason))
	}
	if json.Unmarshal(fields["command"], &server.Command) != nil || !filepath.IsAbs(server.Command) {
		return invalid("command must be an absolute path")
	}
	var args []*string
	if json.Unmarshal(fields["args"], &args) != nil {
		return invalid("args must be an array of strings")
	}
	for i, arg := range args {
		if arg == nil {
			return invalid(fmt.Sprintf("args[%d] must be a string", i))
		}
		server.Args = append(server.Args, *arg)
	}
	var env []struct {
		Value *string `json:"value"`
		Name  string  `json:"name"`
	}
	if json.Unmarshal(fields["env"], &env) != nil {
		return invalid("env must contain string name/value pairs")
	}
	seen := make(map[string]bool, len(env))
	for i, pair := range env {
		if pair.Name == "" || pair.Value == nil || seen[pair.Name] {
			return invalid(fmt.Sprintf("env[%d] requires a unique non-empty name and a string value", i))
		}
		seen[pair.Name] = true
		server.Env = append(server.Env, protocol.ACPEnvVariable{Name: pair.Name, Value: *pair.Value})
	}
	return server, nil
}

func decodeHTTP(name string, fields map[string]json.RawMessage) (protocol.ACPMCPServer, *rpcError) {
	server := protocol.ACPMCPServer{Name: name, Type: "http", Headers: []protocol.ACPHTTPHeader{}}
	invalid := func(reason string) (protocol.ACPMCPServer, *rpcError) {
		return protocol.ACPMCPServer{}, invalidParams(fmt.Sprintf("MCP server %q: %s", name, reason))
	}
	if json.Unmarshal(fields["url"], &server.URL) != nil || server.URL == "" {
		return invalid("url must be a non-empty string")
	}
	var headers []struct {
		Value *string `json:"value"`
		Name  string  `json:"name"`
	}
	if json.Unmarshal(fields["headers"], &headers) != nil {
		return invalid("headers must contain string name/value pairs")
	}
	for i, pair := range headers {
		if pair.Name == "" || pair.Value == nil {
			return invalid(fmt.Sprintf("headers[%d] requires a non-empty name and a string value", i))
		}
		server.Headers = append(server.Headers, protocol.ACPHTTPHeader{Name: pair.Name, Value: *pair.Value})
	}
	return server, nil
}
