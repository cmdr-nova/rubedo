package daemon

import (
	"encoding/json"
	"net/http"
	"testing"
)

func TestGetSettingsPropagatesMCPOAuth(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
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
				"secret_presence":      map[string]any{"bearer_token": false, "environment": []string{}, "headers": []string{}},
				"auth":                 map[string]any{"state": "none", "account": nil, "expires_at": nil, "scope": nil, "step_up": nil, "reason": nil, "client": nil},
			}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"providers":          map[string]any{"default_profile": nil, "profiles": map[string]any{}},
			"mcp":                map[string]any{"definitions": map[string]any{"plain": def("https://plain.example/mcp", false), "hosted": def("https://hosted.example/mcp", true)}},
			"extensions":         map[string]any{"defaults": map[string]bool{}},
			"extension_settings": map[string]any{"sections": []any{}},
			"capabilities":       map[string]any{"preferences": map[string]bool{}},
			"models":             map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}, "cache_ttl_priors": []any{}},
			"ui":                 map[string]any{"thinking": false, "tools": false, "dismissed_notices": []string{}, "web_allow": []string{}},
			"group_resources":    groups,
		})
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
}
