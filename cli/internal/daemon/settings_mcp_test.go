package daemon

import (
	"encoding/json"
	"errors"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/testwire"
)

// serveSettings answers GET /settings with two http servers, plain (no OAuth)
// and hosted, whose saved ceiling is `ceiling` (nil when they name none).
func serveSettings(t *testing.T, w http.ResponseWriter, ceiling any) {
	t.Helper()
	w.Header().Set("Content-Type", "application/json")
	groups := map[string]any{}
	for _, name := range []string{"providers", "mcp", "extensions", "extension_settings", "capabilities", "models", "ui"} {
		groups[name] = map[string]any{"url": "/settings/" + name, "etag": `"` + name + `-1"`}
	}
	def := func(url string, oauth bool) map[string]any {
		return map[string]any{
			"enabled":              true,
			"transport":            "http",
			"socket":               nil,
			"channel":              false,
			"command":              nil,
			"arguments":            []string{},
			"cwd":                  nil,
			"url":                  url,
			"environment":          map[string]any{},
			"headers":              map[string]any{},
			"bearer_token_env_var": nil,
			"oauth":                oauth,
			"enabled_tools":        nil,
			"disabled_tools":       []string{},
			"startup_timeout_ms":   20000,
			"call_timeout_ms":      60000,
			"max_call_timeout_ms":  ceiling,
			"protocol_version":     nil,
			"secret_presence":      map[string]any{"bearer_token": false, "environment": []string{}, "headers": []string{}},
			"auth":                 map[string]any{"state": "none", "account": nil, "expires_at": nil, "scope": nil, "step_up": nil, "reason": nil, "client": nil, "client_issuer": nil},
		}
	}
	hosted := def("https://hosted.example/mcp", true)
	hosted["auth"].(map[string]any)["client_issuer"] = "https://auth.example"
	err := json.NewEncoder(w).Encode(map[string]any{
		"providers":          map[string]any{"default_profile": nil, "profiles": map[string]any{}},
		"mcp":                map[string]any{"definitions": map[string]any{"plain": def("https://plain.example/mcp", false), "hosted": hosted}},
		"extensions":         map[string]any{"defaults": map[string]bool{}},
		"extension_settings": map[string]any{"sections": []any{}},
		"capabilities":       map[string]any{"preferences": map[string]bool{}},
		"models":             map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}},
		"ui":                 map[string]any{"thinking": false, "tools": false, "dismissed_notices": []string{}, "web_allow": []string{}},
		"group_resources":    groups,
	})
	if err != nil {
		t.Error(err)
	}
}

func TestGetSettingsPropagatesMCPOAuth(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		serveSettings(t, w, nil)
	})

	settings, err := GetSettings(t.Context(), conn)
	if err != nil {
		t.Fatal(err)
	}
	if settings.MCP["plain"].OAuth == nil || *settings.MCP["plain"].OAuth {
		t.Fatalf("expected plain.OAuth=false, got %v", settings.MCP["plain"].OAuth)
	}
	if settings.MCP["hosted"].OAuth == nil || !*settings.MCP["hosted"].OAuth {
		t.Fatalf("expected hosted.OAuth=true, got %v", settings.MCP["hosted"].OAuth)
	}
	if got := settings.Credentials.MCP["hosted"].Auth.ClientIssuer; got != "https://auth.example" {
		t.Fatalf("expected hosted client issuer, got %q", got)
	}
}

// A server saved without a ceiling, read and saved again with an unrelated
// change, sends none, so its saved definition and fingerprint stay as they
// were; a ceiling the server set goes back as it was.
func TestSaveMCPSendsOnlyACeilingTheServerSet(t *testing.T) {
	for _, ceiling := range []any{nil, 600000} {
		var sent map[string]any
		conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPatch {
				_ = json.NewDecoder(r.Body).Decode(&sent)
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(http.StatusServiceUnavailable)
				_ = json.NewEncoder(w).Encode(map[string]any{"type": "about:blank", "title": "Recorded", "status": 503, "detail": "the test keeps the patch", "code": "settings_unavailable"})
				return
			}
			serveSettings(t, w, ceiling)
		})
		settings, err := GetSettings(t.Context(), conn)
		if err != nil {
			t.Fatal(err)
		}
		server := settings.MCP["plain"]
		server.Channel = true
		_, _ = SaveMCP(t.Context(), conn, "", MCPUpdateRequest{Name: "plain", ETag: `"mcp-1"`, Server: &server})
		definitions, _ := sent["definitions"].(map[string]any)
		definition, _ := definitions["plain"].(map[string]any)
		if definition == nil {
			t.Fatalf("no definition patch was sent: %v", sent)
		}
		got, present := definition["max_call_timeout_ms"]
		switch {
		case ceiling == nil && present:
			t.Fatalf("a server without a ceiling was sent %v", got)
		case ceiling != nil && got != float64(600000):
			t.Fatalf("a set ceiling went back as %v", got)
		}
	}
}

// A server that fails its connection check is refused with what the daemon
// said, and as an answer it is sure of: nothing was saved, so the save is not
// reported as one that may have gone through.
func TestSaveMCPReportsAFailedCheckAsARefusal(t *testing.T) {
	detail := "MCP server 'docs' failed its connection check, so nothing was saved: the MCP server exited with status 1"
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		testwire.WriteProblem(w, http.StatusUnprocessableEntity, protocol.ProblemMcpServerUnreachable, detail)
	})
	server := config.MCPServer{Type: "stdio", Command: "docs-server"}
	_, err := SaveMCP(t.Context(), conn, "", MCPUpdateRequest{Name: "docs", ETag: `"mcp-1"`, Server: &server})
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); uncertain {
		t.Fatalf("a refused check was reported as uncertain: %v", err)
	}
	refusal, ok := errors.AsType[*APIError](err)
	if !ok || refusal.Code != protocol.ProblemMcpServerUnreachable || err.Error() != detail {
		t.Fatalf("SaveMCP returned %#v", err)
	}
}
