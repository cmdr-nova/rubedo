// Each api-key and cloud provider row walks its own questions to a saved
// setup. A fake daemon answers the catalogue, key, and settings requests, so
// these check which questions each row asks and what setup it saves, without
// a real daemon or provider.
package accounts

import (
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/testutil"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/testwire"

	tea "charm.land/bubbletea/v2"
)

// wizardDaemon records the key accounts the wizard saves and answers the
// catalogue with models.
type wizardDaemon struct {
	mu      sync.Mutex
	keys    []map[string]any
	patches []map[string]any
	models  []string
}

func (d *wizardDaemon) savedKeys() []map[string]any {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]map[string]any(nil), d.keys...)
}

func newWizardDaemon(t *testing.T, models ...string) (*wizardDaemon, *daemon.Connection) {
	t.Helper()
	fake := &wizardDaemon{models: models}
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/auth/keys/"):
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("key body is not JSON: %s", data)
			}
			fake.mu.Lock()
			fake.keys = append(fake.keys, body)
			fake.mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "saved-key", "provider": body["provider"], "label": "", "detail": "", "kind": "key", "source": "saved",
				"endpoint": body["endpoint"], "limited_until": nil, "email": nil, "plan": nil, "needs_sign_in": false, "selected_by_profiles": []string{}, "rotated_by_profiles": []string{},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/models":
			items := []any{}
			for _, id := range fake.models {
				items = append(items, testwire.Model(id))
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "next": nil})
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("settings body is not JSON: %s", data)
			}
			fake.mu.Lock()
			fake.patches = append(fake.patches, body)
			fake.mu.Unlock()
			_ = json.NewEncoder(w).Encode(testwire.SettingsChange("providers", map[string]any{"default_profile": nil, "profiles": map[string]any{}}))
		case r.Method == http.MethodGet && r.URL.Path == "/auth":
			_ = json.NewEncoder(w).Encode(map[string]any{"providers": []any{}, "accounts": []any{}})
		case r.URL.Path == "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	return fake, conn
}

// wizardRun drives a login screen and remembers the setup it saved.
type wizardRun struct {
	t     *testing.T
	m     Model
	saved *providerSavedMsg
}

// step runs msg and every command it leads to, feeding answers back.
func (r *wizardRun) step(msg tea.Msg) {
	r.t.Helper()
	queue := []tea.Msg{msg}
	for len(queue) > 0 {
		next := queue[0]
		queue = queue[1:]
		if saved, ok := next.(providerSavedMsg); ok {
			r.saved = &saved
		}
		var cmd tea.Cmd
		r.m, cmd = r.m.Update(next)
		queue = append(queue, wizardResults(cmd)...)
	}
}

// wizardResults runs cmd, dropping timers: a command still waiting after a
// moment is a cursor blink or a poll.
func wizardResults(cmd tea.Cmd) []tea.Msg {
	if cmd == nil {
		return nil
	}
	done := make(chan tea.Msg, 1)
	go func() { done <- cmd() }()
	var msg tea.Msg
	select {
	case msg = <-done:
	case <-time.After(2 * time.Second):
		return nil
	}
	switch msg := msg.(type) {
	case nil:
		return nil
	case tea.BatchMsg:
		var out []tea.Msg
		for _, c := range msg {
			out = append(out, wizardResults(c)...)
		}
		return out
	case DoneMsg:
		return nil
	}
	return []tea.Msg{msg}
}

// answer expects the screen to ask step, then types value and presses enter.
func (r *wizardRun) answer(step LoginStep, value string) {
	r.t.Helper()
	r.expect(step)
	r.m.TextInput.SetValue(value)
	r.step(tea.KeyPressMsg{Code: tea.KeyEnter})
}

func (r *wizardRun) pick(step LoginStep, id string) {
	r.t.Helper()
	r.expect(step)
	r.step(pickSelectMsg{ID: id})
}

func (r *wizardRun) expect(step LoginStep) {
	r.t.Helper()
	if r.m.Step != step {
		r.t.Fatalf("the wizard is on step %v, want %v (error %q)", r.m.Step, step, r.m.Error)
	}
}

func (r *wizardRun) result() config.Settings {
	r.t.Helper()
	if r.saved == nil || r.saved.Err != nil {
		r.t.Fatalf("the wizard did not save: %+v", r.saved)
	}
	return r.saved.Settings
}

func newWizardRun(t *testing.T, conn *daemon.Connection, hint string, extra ...map[string]config.Settings) *wizardRun {
	t.Helper()
	m := New(conn, hint, nil)
	m.SetSize(120, 40)
	run := &wizardRun{t: t, m: m}
	t.Cleanup(func() { _ = run.m.Close() })
	profiles := config.Profiles{Active: "work", ETag: `"providers-a"`, Providers: map[string]config.Settings{
		"work": {Extension: "openai", Model: "gpt-5", BaseURL: "https://api.openai.com/v1", Protocol: "responses", HasKey: true},
	}}
	for _, more := range extra {
		maps.Copy(profiles.Providers, more)
	}
	listed := daemon.SignIns{Logins: []daemon.SignIn{{Provider: "claude", Label: "Claude", Protocol: "chat_completions", Flows: []string{"browser"}}}}
	run.step(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return run
}

// startKeyRow opens the api-key list, picks row, and names the setup.
func (r *wizardRun) startKeyRow(row, name string) {
	r.t.Helper()
	r.pick(StepChoose, "keys")
	r.pick(StepAddKey, row)
	r.answer(StepName, name)
}

func (r *wizardRun) manualModel(model string) {
	r.t.Helper()
	r.pick(StepModels, "manual")
	r.answer(StepModel, model)
}

func TestLoginWizardManualProviderChoosesItsProtocolAndPinsTheKey(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "wanderer")
	// The name hint names no saved setup or sign-in, so it asks for an endpoint.
	run.answer(StepBaseURL, "https://wanderer.example/v1")
	run.answer(StepAPIKey, "sk-wanderer")
	run.expect(StepProtocol)
	run.step(tea.KeyPressMsg{Code: tea.KeyDown})
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.manualModel("hermit-mini")
	got := run.result()
	if run.saved.Name != "wanderer" || got.Extension != "openai" || got.BaseURL != "https://wanderer.example/v1" || got.Protocol != "chat_completions" ||
		got.Model != "hermit-mini" || got.APIKey != "" || got.AccountID == nil || *got.AccountID != "saved-key" {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["api_key"] != "sk-wanderer" || keys[0]["endpoint"] != "https://wanderer.example/v1" {
		t.Fatalf("saved keys %+v", keys)
	}
}

func TestLoginWizardCloudRowsSaveWithoutAKey(t *testing.T) {
	_, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-vertex", "vertex")
	run.answer(StepProject, "fixture-project")
	run.answer(StepLocation, "europe-west4")
	run.manualModel("gemini-fixture")
	if got := run.result(); got.Extension != "vertex" || got.Model != "gemini-fixture" || hasKey(got) || got.AccountID != nil ||
		deref(got.Project) != "fixture-project" || deref(got.Location) != "europe-west4" {
		t.Fatalf("vertex saved %+v", got)
	}

	// Blank answers leave Bedrock to the daemon host's AWS environment.
	run = newWizardRun(t, conn, "")
	run.startKeyRow("add-bedrock", "bedrock")
	run.answer(StepBaseURL, "")
	run.answer(StepAPIKey, "")
	run.manualModel("anthropic.claude-fixture")
	if got := run.result(); got.Extension != "bedrock" || got.BaseURL != "" || hasKey(got) || got.Project != nil {
		t.Fatalf("bedrock saved %+v", got)
	}
}

func TestLoginWizardKeyRowsKeepTheirDefaultEndpoint(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-opencode-go", "opencode-go")
	run.expect(StepBaseURL)
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "sk-go")
	run.manualModel("glm-fixture")
	const goEndpoint = "https://opencode.ai/inference/go/v1"
	if got := run.result(); got.Extension != "opencode-go" || got.BaseURL != goEndpoint || got.Protocol != "chat_completions" || got.AccountID == nil {
		t.Fatalf("opencode-go saved %+v", got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != goEndpoint {
		t.Fatalf("the key was not saved at the default endpoint: %+v", keys)
	}

	// Zen's free models need no key.
	run = newWizardRun(t, conn, "")
	run.startKeyRow("add-opencode-zen", "opencode-zen")
	run.expect(StepBaseURL)
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "")
	run.manualModel("glm-free")
	if got := run.result(); got.Extension != "opencode-zen" || got.BaseURL != "https://opencode.ai/zen/v1" || got.Protocol != "chat_completions" || hasKey(got) {
		t.Fatalf("opencode-zen saved %+v", got)
	}
}

// An Anthropic API key rides the claude extension, which otherwise signs in:
// the row asks for the key, not an endpoint or a sign-in.
func TestLoginWizardAnthropicKeyRowAsksForTheKey(t *testing.T) {
	_, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-anthropic", "claude")
	run.answer(StepAPIKey, "sk-ant-fixture")
	run.manualModel("claude-fixture")
	if got := run.result(); run.saved.Name != "claude" || got.Extension != "claude" || got.BaseURL != "" || got.APIKey != "sk-ant-fixture" || got.Protocol != "chat_completions" {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}

	// Naming the saved key setup selects it as it stands rather than signing in.
	keyed := config.Settings{Extension: "claude", Model: "claude-fixture", Protocol: "chat_completions", HasKey: true}
	run = newWizardRun(t, conn, "claude", map[string]config.Settings{"claude": keyed})
	if got := run.result(); run.saved.Name != "claude" || got.Extension != "claude" || got.Model != "claude-fixture" {
		t.Fatalf("re-selecting saved %q as %+v", run.saved.Name, got)
	}
}

func TestLoginWizardGoogleAIStudioOffersDiscoveredModels(t *testing.T) {
	const native = "https://generativelanguage.googleapis.com/v1beta"
	fake, conn := newWizardDaemon(t, "gemini-discovered")
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-google-ai-studio", "studio")
	run.expect(StepBaseURL)
	if got := run.m.TextInput.Value(); got != native {
		t.Fatalf("the endpoint question offers %q, want the native endpoint", got)
	}
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "AIza-fixture")
	run.pick(StepModels, "model:gemini-discovered")
	if got := run.result(); got.Extension != "google-ai-studio" || got.BaseURL != native || got.Model != "gemini-discovered" || got.AccountID == nil || got.APIKey != "" {
		t.Fatalf("saved %+v", got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != native {
		t.Fatalf("the key was not saved at the native endpoint: %+v", keys)
	}
}

// A saved setup may leave its endpoint to the extension. A new key still
// needs a concrete endpoint, so editing its credential offers the native one
// and saves the key and the setup there.
func TestLoginWizardEditingAnEndpointlessSetupSavesTheKeyAtTheNativeEndpoint(t *testing.T) {
	const native = "https://generativelanguage.googleapis.com/v1beta"
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "", map[string]config.Settings{"studio": {Extension: "google-ai-studio", Model: "gemini-fixture", Protocol: "chat_completions"}})
	run.m.advanced = true
	run.m.backToChoose()
	run.m.editCredential("studio")
	if run.m.Step == StepCredential {
		run.step(pickSelectMsg{ID: anotherAccount})
	}
	run.expect(StepBaseURL)
	if got := run.m.TextInput.Value(); got != native {
		t.Fatalf("editing offers endpoint %q, want the native one", got)
	}
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "AIza-edit")
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != native {
		t.Fatalf("the key was not saved at the native endpoint: %+v", keys)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.patches) != 1 {
		t.Fatalf("saved the setup %d times", len(fake.patches))
	}
	profile, _ := fake.patches[0]["profiles"].(map[string]any)["studio"].(map[string]any)
	if profile["endpoint"] != native || profile["account_id"] != "saved-key" || profile["model"] != "gemini-fixture" {
		t.Fatalf("the edited setup was saved as %+v", profile)
	}
}
