// A profile's agent must survive the typed settings adapter both ways: read
// as the daemon lists it, and saved as a merge that removes what the caller
// dropped. A loopback test peer, not a daemon, owns these fixtures.
package daemon

import (
	"encoding/json"
	"net/http"
	"reflect"
	"testing"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/testwire"
)

func TestAgentProfileSettingsRoundTrip(t *testing.T) {
	profile := func(agent any) map[string]any {
		return map[string]any{
			"extension": "acp", "endpoint": nil, "protocol": "responses", "model": "gemini-fixture", "effort": nil,
			"image_edge": nil, "account_id": nil, "account_ids": nil, "project": nil, "location": nil, "has_key": false, "rotation": "failover",
			"agent": agent,
		}
	}
	listed := map[string]any{
		"command":     []string{"agy", "acp"},
		"environment": map[string]any{"KEY": map[string]string{"source": "env", "value": "AGY_KEY"}, "TERM": map[string]string{"source": "literal", "value": "dumb"}},
		"mode":        "plan", "flavor": "antigravity", "models": []string{"gemini-fixture"}, "fallback": "plain",
	}
	var sent []map[string]any
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet && r.URL.Path == "/settings" {
			settings := testwire.Settings()
			settings["providers"] = map[string]any{"default_profile": "plain", "profiles": map[string]any{"agy": profile(listed), "plain": profile(nil)}}
			_ = json.NewEncoder(w).Encode(settings)
			return
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		for _, change := range body["profiles"].(map[string]any) {
			sent = append(sent, change.(map[string]any))
		}
		testwire.WriteProblem(w, http.StatusConflict, "profile_exists", "fixture refusal")
	})
	got, err := ProviderProfiles(t.Context(), conn)
	if err != nil {
		t.Fatal(err)
	}
	want := &config.Agent{
		Command: []string{"agy", "acp"}, Mode: "plan", Flavor: config.AgentAntigravity, Models: []string{"gemini-fixture"}, Fallback: "plain",
		Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "TERM": {Value: "dumb"}},
	}
	if agent := got.Providers["agy"].Agent; !reflect.DeepEqual(agent, want) {
		t.Fatalf("GET read the agent as %+v", agent)
	}
	if agent := got.Providers["plain"].Agent; agent != nil {
		t.Fatalf("a profile without an agent read %+v", agent)
	}

	// The edit drops a variable, the mode and the models, and keeps the rest.
	edited := got.Providers["agy"]
	edited.Agent = &config.Agent{
		Command: []string{"agy", "acp", "--verbose"}, Flavor: config.AgentAntigravity, Fallback: "plain",
		Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "TERM": nil},
	}
	for _, settings := range []config.Settings{edited, got.Providers["plain"]} {
		validated, err := settings.Validate()
		if err != nil {
			t.Fatal(err)
		}
		if err := SaveProvider(t.Context(), conn, settings.ProfileName, validated, got.ETag); err == nil {
			t.Fatal("fixture refused save, adapter accepted it")
		}
	}
	if len(sent) != 2 {
		t.Fatalf("%d saves reached the peer", len(sent))
	}
	wantPatch := map[string]any{
		"command":     []any{"agy", "acp", "--verbose"},
		"environment": map[string]any{"KEY": map[string]any{"source": "env", "value": "AGY_KEY"}, "TERM": nil},
		"mode":        nil, "flavor": "antigravity", "models": nil, "fallback": "plain",
	}
	if !reflect.DeepEqual(sent[0]["agent"], wantPatch) {
		t.Fatalf("the agent was saved as %v", sent[0]["agent"])
	}
	if _, present := sent[1]["agent"]; present {
		t.Fatalf("a profile without an agent sent one: %v", sent[1])
	}
}

func TestAgentProfileNeedsACommandAndVariableNames(t *testing.T) {
	base := config.Settings{Extension: "acp", Model: "fixture", Protocol: "responses"}
	for name, agent := range map[string]config.Agent{
		"no command":    {},
		"blank command": {Command: []string{" "}},
		"bad name":      {Command: []string{"agy"}, Env: map[string]*config.AgentValue{"1KEY": {Value: "v"}}},
		"bad reference": {Command: []string{"agy"}, Env: map[string]*config.AgentValue{"KEY": {Value: "not a name", FromEnv: true}}},
	} {
		settings := base
		settings.Agent = &agent
		if _, err := settings.Validate(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	settings := base
	settings.Agent = &config.Agent{Command: []string{"agy", "acp"}, Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "GONE": nil}}
	if validated, err := settings.Validate(); err != nil || validated.Agent == nil {
		t.Fatalf("a valid agent was refused: %v", err)
	}
}
