// SaveMCP turns a typed secret patch and a server's tool allowlist into the
// settings merge patch. An omitted field must keep what is saved, a nil entry
// must remove only its name, a clear must name every stored entry, a server
// with no allowlist must send null, because an empty list allows no tool at
// all, and a server without a protocol version pin must not send one, so a pin
// saved elsewhere is kept.
package daemon

import (
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"slices"
	"sync"
	"testing"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

// mcpSecretChoice is what one generated patch does to one secret field.
type mcpSecretChoice int

const (
	mcpSecretKeep mcpSecretChoice = iota
	mcpSecretEdit
	mcpSecretClear
)

func drawMCPSecretMap(rt *rapid.T, label string) (map[string]*string, mcpSecretChoice) {
	choice := mcpSecretChoice(rapid.IntRange(0, 2).Draw(rt, label+" choice"))
	if choice != mcpSecretEdit {
		return nil, choice
	}
	entries := map[string]*string{}
	for _, name := range rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, label+" names") {
		if rapid.Bool().Draw(rt, label+" "+name+" removed") {
			entries[name] = nil
		} else {
			entries[name] = new(rapid.SampledFrom([]string{"one", "two"}).Draw(rt, label+" "+name+" value"))
		}
	}
	return entries, choice
}

func TestSaveMCPSendsTheSecretAndAllowlistPatch(t *testing.T) {
	var mu sync.Mutex
	var body map[string]any
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPatch || r.URL.Path != "/settings/mcp" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			http.NotFound(w, r)
			return
		}
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		body = nil
		_ = json.Unmarshal(raw, &body)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(testwire.SettingsChange("mcp", map[string]any{"definitions": map[string]any{}}))
	})
	property.Check(t, func(rt *rapid.T) {
		stored := MCPSecretNames{
			Headers: rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, "stored headers"),
			Env:     rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, "stored env"),
		}
		var patch MCPSecretsPatch
		token := rapid.IntRange(0, 2).Draw(rt, "bearer token")
		switch token {
		case 1:
			patch.BearerToken = new("token")
		case 2:
			patch.RemoveBearerToken = true
		}
		var headers, env mcpSecretChoice
		patch.Headers, headers = drawMCPSecretMap(rt, "headers")
		patch.ClearHeaders = headers == mcpSecretClear
		patch.Env, env = drawMCPSecretMap(rt, "env")
		patch.ClearEnv = env == mcpSecretClear
		tools := rapid.SampledFrom([][]string{nil, {}, {"echo"}, {"echo", "read"}}).Draw(rt, "enabled tools")
		pin := rapid.SampledFrom([]string{"", "2025-03-26", "2024-11-05"}).Draw(rt, "protocol version")
		server := config.MCPServer{Type: "http", URL: "http://127.0.0.1:1/mcp", Enabled: new(false), EnabledTools: tools, ProtocolVersion: pin}

		if _, err := SaveMCP(t.Context(), conn, "s", MCPUpdateRequest{Name: "server", ETag: `"mcp-a"`, Server: &server, Secrets: patch, StoredSecrets: stored}); err != nil {
			rt.Fatal(err)
		}
		mu.Lock()
		sent := body
		mu.Unlock()
		definition, _ := sent["definitions"].(map[string]any)["server"].(map[string]any)
		if definition == nil {
			rt.Fatalf("patch names no server: %v", sent)
		}
		if enabled, present := definition["enabled_tools"]; !present || (len(tools) == 0) != (enabled == nil) {
			rt.Fatalf("allowlist %v sent as %v (present %v)", tools, enabled, present)
		}
		if len(tools) > 0 && !slices.Equal(toStrings(definition["enabled_tools"]), tools) {
			rt.Fatalf("allowlist %v sent as %v", tools, definition["enabled_tools"])
		}
		secrets, _ := definition["secrets"].(map[string]any)
		bearer, present := secrets["bearer_token"]
		switch {
		case token == 0 && present, token == 1 && bearer != "token", token == 2 && (!present || bearer != nil):
			rt.Fatalf("bearer choice %d sent as %v (present %v)", token, bearer, present)
		}
		checkMCPSecretMap(rt, "headers", secrets, "headers", patch.Headers, headers, stored.Headers)
		checkMCPSecretMap(rt, "environment", secrets, "environment", patch.Env, env, stored.Env)
		checkMCPPin(rt, definition, pin)
	})
}

func checkMCPPin(rt *rapid.T, definition map[string]any, pin string) {
	sent, present := definition["protocol_version"]
	if present != (pin != "") || (present && sent != pin) {
		rt.Fatalf("protocol version %q sent as %v (present %v)", pin, sent, present)
	}
}

func checkMCPSecretMap(rt *rapid.T, label string, secrets map[string]any, key string, edit map[string]*string, choice mcpSecretChoice, stored []string) {
	got, present := secrets[key]
	if choice == mcpSecretKeep {
		if present {
			rt.Fatalf("kept %s sent %v", label, got)
		}
		return
	}
	want := map[string]any{}
	if choice == mcpSecretClear {
		for _, name := range stored {
			want[name] = nil
		}
	} else {
		for name, value := range edit {
			if value == nil {
				want[name] = nil
			} else {
				want[name] = *value
			}
		}
	}
	sent, _ := got.(map[string]any)
	if !present || sent == nil || !maps.Equal(sent, want) {
		rt.Fatalf("%s choice %d sent %v, want %v", label, choice, got, want)
	}
}

func toStrings(value any) []string {
	items, _ := value.([]any)
	result := []string{}
	for _, item := range items {
		text, _ := item.(string)
		result = append(result, text)
	}
	return result
}
