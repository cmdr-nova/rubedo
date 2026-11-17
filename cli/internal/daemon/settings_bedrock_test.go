// Bedrock API mode must survive the typed settings adapter and conditional
// edits. A loopback test peer, not a provider or daemon, owns these fixtures.
package daemon

import (
	"albedo/cli/internal/config"
	"encoding/json"
	"io"
	"net/http"
	"sync/atomic"
	"testing"
)

func TestBedrockAPISettingsRoundTrip(t *testing.T) {
	for _, api := range []any{nil, "messages", "converse"} {
		t.Run(stringOrDefault(api), func(t *testing.T) {
			profile := map[string]any{"extension": "bedrock", "api": api, "endpoint": nil,
				"protocol": "chat_completions", "model": "amazon.nova-pro-v1:0", "effort": nil,
				"image_edge": nil, "account_id": nil, "account_ids": []string{"first", "second"}, "project": nil, "location": nil, "has_key": true, "rotation": "spread"}
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				if r.Method == http.MethodGet && r.URL.Path == "/settings" {
					groups := map[string]any{}
					for _, name := range []string{"providers", "mcp", "extensions", "extension_settings", "capabilities", "models", "ui"} {
						groups[name] = map[string]any{"url": "/settings?group=" + name, "etag": `"` + name + `-1"`}
					}
					_ = json.NewEncoder(w).Encode(map[string]any{
						"providers":          map[string]any{"default_profile": "aws", "profiles": map[string]any{"aws": profile}},
						"mcp":                map[string]any{"definitions": map[string]any{}},
						"extensions":         map[string]any{"defaults": map[string]bool{}},
						"extension_settings": map[string]any{"sections": []any{}},
						"capabilities":       map[string]any{"preferences": map[string]bool{}},
						"models":             map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}, "cache_ttl_priors": []any{}},
						"ui":                 map[string]any{"thinking": false, "tools": false, "dismissed_notices": []string{}, "web_allow": []string{}},
						"group_resources":    groups,
					})
					return
				}
				if r.Method != http.MethodPatch || r.URL.String() != "/settings?group=providers" || r.Header.Get("If-Match") != `"providers-1"` {
					t.Errorf("wrong provider save: %s %s %v", r.Method, r.URL, r.Header)
				}
				var body map[string]any
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					t.Error(err)
				}
				sent := body["profiles"].(map[string]any)["aws"].(map[string]any)
				if api == nil {
					if _, present := sent["api"]; present {
						t.Errorf("default API must stay omitted: %v", sent)
					}
				} else if sent["api"] != api {
					t.Errorf("save changed API: %v", sent)
				}
				ids, ok := sent["account_ids"].([]any)
				if !ok || len(ids) != 2 || ids[0] != "first" || ids[1] != "second" || sent["account_id"] != nil || sent["rotation"] != "spread" {
					t.Errorf("save changed explicit rotation: %v", sent)
				}
				if sent["protocol"] != "chat_completions" || sent["extension"] != "bedrock" {
					t.Errorf("save changed replay: %v", sent)
				}
				w.WriteHeader(http.StatusConflict)
				_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":409,"code":"profile_exists","detail":"fixture refusal"}`)
			})
			got, err := ProviderProfiles(t.Context(), conn)
			if err != nil {
				t.Fatal(err)
			}
			settings := got.Providers["aws"]
			wantAPI, _ := api.(string)
			if settings.AccountID != nil || len(settings.AccountIDs) != 2 || settings.AccountIDs[0] != "first" || settings.AccountIDs[1] != "second" || settings.API != wantAPI || settings.Protocol != "chat_completions" || !settings.HasKey || got.ETag != `"providers-1"` {
				t.Fatalf("GET lost profile settings: %+v", got)
			}
			validated, err := settings.Validate()
			if err != nil {
				t.Fatal(err)
			}
			if err := SaveProvider(t.Context(), conn, "aws", validated, got.ETag); err == nil {
				t.Fatal("fixture refused save, adapter accepted it")
			}
		})
	}
}

func stringOrDefault(api any) string {
	if value, ok := api.(string); ok {
		return value
	}
	return "default"
}

func TestBedrockAPISaveRequiresObservedValidatorAndDoesNotRetryConflict(t *testing.T) {
	var calls atomic.Int32
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		profile := body["profiles"].(map[string]any)["aws"].(map[string]any)
		if profile["api"] != "converse" || r.Header.Get("If-Match") != `"observed"` {
			t.Errorf("lost conditional API patch: %v %v", body, r.Header)
		}
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":412,"code":"precondition_failed","detail":"fixture stale validator"}`)
	})
	settings := config.Settings{Extension: "bedrock", API: "converse", Model: "fixture", Protocol: "chat_completions"}
	if err := SaveProvider(t.Context(), conn, "aws", settings, ""); err == nil || calls.Load() != 0 {
		t.Fatal("unobserved patch reached peer")
	}
	if err := SaveProvider(t.Context(), conn, "aws", settings, `"observed"`); err == nil || calls.Load() != 1 {
		t.Fatalf("conditional patch retried: %v, %d calls", err, calls.Load())
	}
}
