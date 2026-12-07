//go:build unix

// The manual openai-compatible provider wizard crosses the composer, the
// daemon's sign-in and model-catalog answers, config.json on disk, and the
// daemon's creds.json. A stubbed daemon cannot prove the real answers lead the
// wizard to that save, or that the key it hands over is the one requests use.
package e2e

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui"

	tea "charm.land/bubbletea/v2"
)

func TestTUILoginAddsAManualProviderThroughTheDaemon(t *testing.T) {
	name, key, model := "wanderer", "sk-wanderer-fixture", "hermit-mini"
	providerRoute(t, echoReply)
	// The wizard uses the suite daemon for profile persistence.
	t.Setenv("ALBEDO_HOME", suite.home)
	preserveLoginState(t, name)
	before, err := daemon.ProviderProfiles(context.Background(), conn(t))
	if err != nil {
		t.Fatalf("suite config: %v", err)
	}
	baseURL := before.Providers[t.Name()].BaseURL
	d := newTUIDriver(t)
	// expect fails unless the wizard is asking this question next.
	expect := func(want tui.LoginStep) {
		t.Helper()
		if d.App.Login.Step != want {
			t.Fatalf("the wizard is on step %v, want %v", d.App.Login.Step, want)
		}
	}

	d.App.Chat.TextArea.SetValue("/login " + name)
	opened, ok := d.Key(tea.KeyEnter).(tui.ChatOpenLoginMsg)
	if !ok || opened.Name != name {
		t.Fatalf("enter did not open /login: %#v", opened)
	}
	// Login.Init asks the daemon what can be signed in to; only its answer
	// applies the hint, which lands on the wizard's base-url question.
	d.Dispatch(opened)
	if d.App.State != tui.AppStateLogin {
		t.Fatalf("the daemon's sign-in answer did not route the hint: state=%v\n%s", d.App.State, d.View())
	}
	expect(tui.StepBaseURL)

	d.App.Login.TextInput.SetValue(baseURL)
	d.Key(tea.KeyEnter)
	// The suite daemon may already hold a key for this endpoint; the
	// chooser then opens, and this wizard adds its own.
	if d.App.Login.Step == tui.StepCredential {
		d.Dispatch(tui.PickerSelectMsg{ID: "signin"})
	}
	expect(tui.StepAPIKey)
	d.App.Login.TextInput.SetValue(key)
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepProtocol)

	// The keyboard alone moves the protocol picker off the default responses.
	d.Key(tea.KeyDown)
	picked, ok := d.Key(tea.KeyEnter).(tui.PickerSelectMsg)
	if !ok || picked.ID != "chat_completions" {
		t.Fatalf("enter did not pick the protocol: %#v", picked)
	}
	// The daemon may advertise endpoint defaults even without models.dev.
	// Manual entry remains available alongside every advertised model.
	d.Dispatch(picked)
	expect(tui.StepModels)
	for {
		selected, found := d.App.Login.ModelPicker.Highlighted()
		if !found {
			t.Fatal("model picker has no manual-entry row")
		}
		if selected.ID == "manual" {
			break
		}
		d.Key(tea.KeyDown)
	}
	manual, ok := d.Key(tea.KeyEnter).(tui.PickerSelectMsg)
	if !ok || manual.ID != "manual" {
		t.Fatalf("manual entry was not selectable: %#v", manual)
	}
	d.Dispatch(manual)
	expect(tui.StepModel)

	d.App.Login.TextInput.SetValue(model)
	// The save lands in config.json; the app reloads it and returns to chat.
	d.Dispatch(d.Key(tea.KeyEnter))
	if d.App.State != tui.AppStateChat || !strings.Contains(d.View(), "› ") || d.App.Profiles.Active != name {
		t.Fatalf("the app did not return to chat with %q active: state=%v active=%q\n%s", name, d.App.State, d.App.Profiles.Active, d.View())
	}

	profiles, err := daemon.ProviderProfiles(context.Background(), conn(t))
	if err != nil {
		t.Fatalf("saved config: %v", err)
	}
	got := profiles.Providers[name]
	want := config.Settings{ProfileName: name, Extension: "openai", BaseURL: baseURL, Model: model, Protocol: "chat_completions", Rotation: "failover", HasKey: true}
	if got.AccountID == nil {
		t.Fatal("saved key was not pinned")
	}
	want.AccountID = got.AccountID
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("config.json kept %+v, want %+v", got, want)
	}
	if profiles.Active != name {
		t.Fatalf("config.json kept %q active, not %q", profiles.Active, name)
	}
	// The key went to the daemon, which sends it with the profile's requests.
	id := cliSession(t, t.TempDir())
	cli(t, "send", id, "which key")
	waitIdle(t, id, t.Name(), 1)
	if requests := suite.provider.requests(t.Name()); requests[len(requests)-1]["authorization"] != "Bearer "+key {
		t.Fatalf("the provider saw authorization %v, not the saved key", requests[len(requests)-1]["authorization"])
	}
}

// Vertex and Bedrock authenticate from the daemon host's own credentials, so
// the wizard asks for a project and location (Vertex) or lets the endpoint and
// key stay blank (Bedrock) and saves a profile with no key.
func TestTUILoginSavesCloudProviderProfiles(t *testing.T) {
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	preserveLoginState(t, "vertex")
	preserveLoginState(t, "bedrock")
	d := newTUIDriver(t)
	expect := func(want tui.LoginStep) {
		t.Helper()
		if d.App.Login.Step != want {
			t.Fatalf("the wizard is on step %v, want %v\n%s", d.App.Login.Step, want, d.View())
		}
	}
	start := func(id, name string) {
		t.Helper()
		d.App.Chat.TextArea.SetValue("/accounts")
		d.Dispatch(d.Key(tea.KeyEnter))
		expect(tui.StepChoose)
		// "API key or endpoint" lists the key providers.
		d.Dispatch(tui.PickerSelectMsg{ID: "keys"})
		expect(tui.StepAddKey)
		d.Dispatch(tui.PickerSelectMsg{ID: id})
		expect(tui.StepName)
		d.App.Login.TextInput.SetValue(name)
		d.Key(tea.KeyEnter)
	}
	finish := func(model string) config.Settings {
		t.Helper()
		expect(tui.StepModels)
		d.Dispatch(tui.PickerSelectMsg{ID: "manual"})
		expect(tui.StepModel)
		d.App.Login.TextInput.SetValue(model)
		d.Dispatch(d.Key(tea.KeyEnter))
		if d.App.State != tui.AppStateChat {
			t.Fatalf("the app did not return to chat: state=%v\n%s", d.App.State, d.View())
		}
		profiles, err := daemon.ProviderProfiles(context.Background(), conn(t))
		if err != nil {
			t.Fatalf("saved config: %v", err)
		}
		return profiles.Providers[d.App.Profiles.Active]
	}

	start("add-vertex", "vertex")
	expect(tui.StepProject)
	d.App.Login.TextInput.SetValue("fixture-project")
	d.Key(tea.KeyEnter)
	expect(tui.StepLocation)
	d.App.Login.TextInput.SetValue("europe-west4")
	d.Dispatch(d.Key(tea.KeyEnter))
	got := finish("gemini-fixture")
	if got.Extension != "vertex" || got.Model != "gemini-fixture" || got.HasKey ||
		deref(got.Project) != "fixture-project" || deref(got.Location) != "europe-west4" {
		t.Fatalf("config.json kept %+v", got)
	}

	// Blank answers fall back to the daemon host's AWS environment.
	start("add-bedrock", "bedrock")
	expect(tui.StepBaseURL)
	d.Key(tea.KeyEnter)
	expect(tui.StepAPIKey)
	d.Dispatch(d.Key(tea.KeyEnter))
	got = finish("anthropic.claude-fixture")
	if got.Extension != "bedrock" || got.BaseURL != "" || got.HasKey || got.Project != nil {
		t.Fatalf("config.json kept %+v", got)
	}

	preserveLoginState(t, "opencode-go")
	start("add-opencode-go", "opencode-go")
	expect(tui.StepBaseURL)
	d.Key(tea.KeyEnter)
	expect(tui.StepAPIKey)
	d.App.Login.TextInput.SetValue("sk-opencode-go-fixture")
	d.Dispatch(d.Key(tea.KeyEnter))
	got = finish("glm-5.3-flash")
	if got.Extension != "opencode-go" || got.BaseURL != "https://opencode.ai/inference/go/v1" || got.Protocol != "chat_completions" || !got.HasKey || got.Model != "glm-5.3-flash" {
		t.Fatalf("config.json kept %+v", got)
	}

	// Zen's free models authenticate as OpenCode's client does, so the key
	// may stay blank; the default endpoint is the gateway root.
	preserveLoginState(t, "opencode-zen")
	start("add-opencode-zen", "opencode-zen")
	expect(tui.StepBaseURL)
	d.Key(tea.KeyEnter)
	expect(tui.StepAPIKey)
	d.Dispatch(d.Key(tea.KeyEnter))
	got = finish("glm-5.3-flash-free")
	if got.Extension != "opencode-zen" || got.BaseURL != "https://opencode.ai/zen/v1" || got.Protocol != "chat_completions" || got.HasKey || got.Model != "glm-5.3-flash-free" {
		t.Fatalf("config.json kept %+v", got)
	}
}

// Signing out never refuses: a key a setup pins after /accounts read its
// list still signs out, the question says what stops, and the daemon drops
// the pin so the setup goes back to automatic.
func TestTUIAccountsSignsOutAPinnedKey(t *testing.T) {
	name := "pins-the-key"
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	connection := conn(t)
	account, err := daemon.PutKeyAccount(t.Context(), connection, "openai", "https://refused.example/v1", "sk-refused-fixture", "refused fixture")
	if err != nil {
		t.Fatalf("save the key account: %v", err)
	}
	removed := false
	t.Cleanup(func() {
		if removed {
			return
		}
		if removeErr := daemon.RemoveAccount(context.Background(), connection, account.ID); removeErr != nil {
			t.Errorf("remove the fixture account: %v", removeErr)
		}
	})
	preserveLoginState(t, name)
	d := newTUIDriver(t)
	d.App.Chat.TextArea.SetValue("/accounts")
	d.Dispatch(d.Key(tea.KeyEnter))
	if d.App.Login.Step != tui.StepChoose || !slices.ContainsFunc(d.App.Login.Accounts, func(a daemon.Account) bool { return a.ID == account.ID }) {
		t.Fatalf("/accounts does not list the fixture account: step %v\n%s", d.App.Login.Step, d.View())
	}
	d.Type("refused fixture")
	if item, ok := d.App.Login.ChoosePicker.Highlighted(); !ok || item.ID != "acct:"+account.ID {
		t.Fatalf("filtering did not reach the fixture account\n%s", d.View())
	}

	profiles, err := daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	pinned := config.Settings{Extension: "openai", BaseURL: "https://refused.example/v1", Model: "fixture", Protocol: "chat_completions", AccountID: &account.ID}
	if err = daemon.SaveProvider(t.Context(), connection, name, pinned, profiles.ETag); err != nil {
		t.Fatalf("pin the account: %v", err)
	}
	d.Dispatch(tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})
	view := strings.Join(strings.Fields(d.View()), " ")
	if d.App.Login.Step != tui.StepRemove || !strings.Contains(view, "refused fixture") || !strings.Contains(view, "refused.example") {
		t.Fatalf("ctrl+x did not ask with the consequence: step %v\n%s", d.App.Login.Step, view)
	}
	d.Dispatch(d.Key(tea.KeyEnter))
	removed = true
	if login := d.App.Login; login.Step != tui.StepChoose || login.Error != "" || login.Status == "" {
		t.Fatalf("the sign-out did not finish: step %v error %q status %q\n%s", login.Step, login.Error, login.Status, d.View())
	}
	if slices.ContainsFunc(d.App.Login.Accounts, func(a daemon.Account) bool { return a.ID == account.ID }) {
		t.Fatalf("the signed-out account is still listed: %+v", d.App.Login.Accounts)
	}
	profiles, err = daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	if got := profiles.Providers[name]; got.AccountID != nil {
		t.Fatalf("the setup still pins the signed-out account: %+v", got)
	}
}

// The OpenCode Go sign-in row reaches the key prompt without asking for an
// endpoint, so its draft must already hold the provider's; the daemon refuses
// a key account without one, and says so rather than blaming the key.
func TestTUILoginOpenCodeGoSignInRowSavesAKeyAccount(t *testing.T) {
	name, key, model := "go-from-signin", "sk-opencode-signin-fixture", "glm-fixture"
	endpoint := "https://opencode.ai/inference/go/v1"
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	connection := conn(t)
	if _, err := daemon.PutKeyAccount(t.Context(), connection, "opencode-go", "", key, ""); err == nil || !strings.Contains(err.Error(), "endpoint is required") {
		t.Fatalf("a key account with no endpoint was not refused for its endpoint: %v", err)
	}
	// Cleanups run last first: the profile goes before the account it pins.
	var accountID string
	t.Cleanup(func() {
		if accountID == "" {
			return
		}
		if removeErr := daemon.RemoveAccount(context.Background(), connection, accountID); removeErr != nil {
			t.Errorf("remove the fixture account: %v", removeErr)
		}
	})
	preserveLoginState(t, name)
	d := newTUIDriver(t)
	expect := func(want tui.LoginStep) {
		t.Helper()
		if d.App.Login.Step != want {
			t.Fatalf("the wizard is on step %v, want %v\nerror %q\n%s", d.App.Login.Step, want, d.App.Login.Error, d.View())
		}
	}
	d.App.Chat.TextArea.SetValue("/login")
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepChoose)
	// Naming a setup that signs in is under advanced.
	d.Dispatch(tui.PickerSelectMsg{ID: "advanced"})
	expect(tui.StepAdvanced)
	d.Dispatch(tui.PickerSelectMsg{ID: "signin:opencode-go"})
	expect(tui.StepProfileName)
	d.App.Login.TextInput.SetValue(name)
	d.Key(tea.KeyEnter)
	// Another test may have left a key at this endpoint; add a new one.
	if d.App.Login.Step == tui.StepCredential {
		d.Dispatch(tui.PickerSelectMsg{ID: "signin"})
	}
	expect(tui.StepAPIKey)
	d.App.Login.TextInput.SetValue(key)
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepModels)
	d.Dispatch(tui.PickerSelectMsg{ID: "manual"})
	expect(tui.StepModel)
	d.App.Login.TextInput.SetValue(model)
	d.Dispatch(d.Key(tea.KeyEnter))
	if d.App.State != tui.AppStateChat || d.App.Profiles.Active != name {
		t.Fatalf("the app did not return to chat with %q active: state=%v active=%q\n%s", name, d.App.State, d.App.Profiles.Active, d.View())
	}

	profiles, err := daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	got := profiles.Providers[name]
	if got.Extension != "opencode-go" || got.BaseURL != endpoint || got.AccountID == nil || got.Model != model {
		t.Fatalf("config.json kept %+v", got)
	}
	accountID = *got.AccountID
	listed, err := daemon.SignInList(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	i := slices.IndexFunc(listed.Accounts, func(a daemon.Account) bool { return a.ID == *got.AccountID })
	if i < 0 || deref(listed.Accounts[i].Endpoint) != endpoint {
		t.Fatalf("the saved key account is not at %s: %+v", endpoint, listed.Accounts)
	}
}

// Exercise the ordinary key-provider flow without network access. The wizard
// can discover models with a saved key or save a profile with no bound key
// (the setup path for a daemon with only environment credentials).
func TestTUILoginGoogleAIStudioAutomatic(t *testing.T) {
	studioSetup(t, "studio-automatic", "")
}

func TestTUILoginGoogleAIStudioSavedKey(t *testing.T) {
	studioSetup(t, "studio-saved-key", "AIza-studio-client-fixture")
}

func studioSetup(t *testing.T, name, key string) {
	t.Helper()
	const model = "gemini-client-fixture"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/v1beta/models" || r.Header.Get("x-goog-api-key") != key {
			http.Error(w, "expected authenticated Gemini model discovery", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"models":[{"name":"models/` + model + `","supportedGenerationMethods":["generateContent"]}]}`))
	}))
	t.Cleanup(upstream.Close)
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	connection := conn(t)
	var accountID string
	t.Cleanup(func() {
		if accountID != "" {
			if err := daemon.RemoveAccount(context.Background(), connection, accountID); err != nil {
				t.Errorf("remove the fixture account: %v", err)
			}
		}
	})
	preserveLoginState(t, name)
	d := newTUIDriver(t)
	expect := func(want tui.LoginStep) {
		t.Helper()
		if d.App.Login.Step != want {
			t.Fatalf("the wizard is on step %v, want %v\nerror %q\n%s", d.App.Login.Step, want, d.App.Login.Error, d.View())
		}
	}
	d.App.Chat.TextArea.SetValue("/login")
	d.Dispatch(d.Key(tea.KeyEnter))
	d.Dispatch(tui.PickerSelectMsg{ID: "keys"})
	expect(tui.StepAddKey)
	d.Type("Google AI Studio")
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepName)
	d.App.Login.TextInput.SetValue(name)
	d.Key(tea.KeyEnter)
	expect(tui.StepBaseURL)
	const nativeEndpoint = "https://generativelanguage.googleapis.com/v1beta"
	if got := d.App.Login.TextInput.Value(); got != nativeEndpoint {
		t.Fatalf("the wizard did not prefill the native endpoint: %q", got)
	}
	endpoint := nativeEndpoint
	if key != "" {
		endpoint = upstream.URL + "/v1beta"
		d.App.Login.TextInput.SetValue(endpoint)
	}
	d.Key(tea.KeyEnter)
	expect(tui.StepAPIKey)
	d.App.Login.TextInput.SetValue(key)
	d.Dispatch(d.Key(tea.KeyEnter))
	accountID = deref(d.App.Login.Draft.AccountID)
	expect(tui.StepModels)
	if key != "" {
		if !slices.Contains(d.App.Login.Catalog, model) {
			t.Fatalf("the wizard did not offer the model from Gemini discovery\n%s", d.View())
		}
		d.Dispatch(tui.PickerSelectMsg{ID: "model:" + model})
	} else {
		d.Dispatch(tui.PickerSelectMsg{ID: "manual"})
		d.App.Login.TextInput.SetValue(model)
		d.Dispatch(d.Key(tea.KeyEnter))
	}
	if d.App.State != tui.AppStateChat || d.App.Profiles.Active != name {
		t.Fatalf("the app did not return to chat with the selected setup: state=%v active=%q", d.App.State, d.App.Profiles.Active)
	}

	profiles, err := daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	got := profiles.Providers[name]
	if got.Extension != "google-ai-studio" || got.BaseURL != endpoint || got.Model != model ||
		got.Protocol != "chat_completions" || got.APIKey != "" || got.HasKey != (key != "") {
		t.Fatalf("the setup lost its endpoint, credentials, or model: %+v", got)
	}
	if key == "" {
		if got.AccountID != nil {
			t.Fatalf("automatic credentials unexpectedly bound an account: %+v", got)
		}
		return
	}
	if accountID == "" || deref(got.AccountID) != accountID {
		t.Fatalf("the setup did not bind the new key account: %+v", got)
	}
	listed, err := daemon.SignInList(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	i := slices.IndexFunc(listed.Accounts, func(a daemon.Account) bool { return a.ID == accountID })
	if i < 0 || listed.Accounts[i].Provider != "google-ai-studio" ||
		listed.Accounts[i].Kind != "key" || deref(listed.Accounts[i].Endpoint) != endpoint {
		t.Fatalf("the setup is not bound to an endpoint-associated Gemini key: %+v", listed.Accounts)
	}
}

// An existing profile can leave baseUrl unset. A new key still needs a
// concrete endpoint, so credential editing asks the user to confirm one.
func TestTUILoginGoogleAIStudioEditsADefaultEndpointKey(t *testing.T) {
	name, key, model := "studio-default-key", "AIza-studio-default-fixture", "gemini-default-fixture"
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	connection := conn(t)
	var accountID string
	t.Cleanup(func() {
		if accountID != "" {
			if err := daemon.RemoveAccount(context.Background(), connection, accountID); err != nil {
				t.Errorf("remove the fixture account: %v", err)
			}
		}
	})
	preserveLoginState(t, name)
	profiles, err := daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	if err = daemon.SaveProvider(t.Context(), connection, name, config.Settings{
		Extension: "google-ai-studio",
		Model:     model,
		Protocol:  "chat_completions",
	}, profiles.ETag); err != nil {
		t.Fatalf("save extension-default setup: %v", err)
	}

	d := newTUIDriver(t)
	d.App.Chat.TextArea.SetValue("/login")
	d.Dispatch(d.Key(tea.KeyEnter))
	d.Dispatch(tui.PickerSelectMsg{ID: "advanced"})
	d.Type(name)
	if picked, ok := d.App.Login.ChoosePicker.Highlighted(); !ok || picked.ID != "use:"+name {
		t.Fatalf("the extension-default setup is not selectable\n%s", d.View())
	}
	d.Dispatch(tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	if d.App.Login.Step == tui.StepCredential {
		d.Dispatch(tui.PickerSelectMsg{ID: "signin"})
	}
	const endpoint = "https://generativelanguage.googleapis.com/v1beta"
	if d.App.Login.Step != tui.StepBaseURL || d.App.Login.TextInput.Value() != endpoint {
		t.Fatalf("editing a setup without an endpoint did not offer the native default\n%s", d.View())
	}
	d.Key(tea.KeyEnter)
	if d.App.Login.Step != tui.StepAPIKey {
		t.Fatalf("editing the setup did not ask for its key: step=%v\n%s", d.App.Login.Step, d.View())
	}
	d.App.Login.TextInput.SetValue(key)
	d.Dispatch(d.Key(tea.KeyEnter))
	accountID = deref(d.App.Login.Draft.AccountID)
	if d.App.Login.Step != tui.StepAdvanced || d.App.Login.Error != "" {
		t.Fatalf("saving the default-endpoint key did not return to the provider list: step=%v error=%q\n%s", d.App.Login.Step, d.App.Login.Error, d.View())
	}

	profiles, err = daemon.ProviderProfiles(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	got := profiles.Providers[name]
	if got.BaseURL != endpoint || got.Model != model || got.AccountID == nil || !got.HasKey || got.APIKey != "" {
		t.Fatalf("editing credentials did not preserve the model and scope the key: %+v", got)
	}
	accountID = *got.AccountID
	listed, err := daemon.SignInList(t.Context(), connection)
	if err != nil {
		t.Fatal(err)
	}
	i := slices.IndexFunc(listed.Accounts, func(a daemon.Account) bool { return a.ID == accountID })
	if i < 0 || listed.Accounts[i].Provider != "google-ai-studio" || listed.Accounts[i].Kind != "key" ||
		deref(listed.Accounts[i].Endpoint) != endpoint {
		t.Fatalf("the default-endpoint setup did not save a concrete Gemini key account: %+v", listed.Accounts)
	}
}

func deref(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}

// preserveLoginState registers cleanup that deletes the temporary provider and
// its API key before restoring the saved config.
func preserveLoginState(t *testing.T, profile string) {
	t.Helper()
	configPath := filepath.Join(suite.home, "config.json")
	saved, err := os.ReadFile(configPath) //nolint:gosec // reads e2e suite config.json in test home
	if err != nil {
		t.Fatal(err)
	}
	connection := conn(t)
	t.Cleanup(func() {
		profiles, readErr := daemon.ProviderProfiles(context.Background(), connection)
		if readErr != nil {
			t.Error(readErr)
			return
		}
		if err := daemon.DeleteProvider(context.Background(), connection, profile, profiles); err != nil {
			t.Errorf("delete temporary provider %q: %v", profile, err)
		}
		if err := os.WriteFile(configPath, saved, 0o600); err != nil { //nolint:gosec // restores e2e suite config.json in test home
			t.Errorf("restore login config: %v", err)
		}
	})
}

// An Anthropic API key rides the claude extension that otherwise signs in,
// so the wizard must ask for the key instead of starting a sign-in, and a
// saved key profile must stay usable with no Claude account signed in.
func TestTUILoginSavesAnAnthropicAPIKeyProfile(t *testing.T) {
	// Naming the profile after the sign-in provider is the hardest case.
	name, key, model := "claude", "sk-ant-fixture", "claude-fixture"
	providerRoute(t, echoReply)
	t.Setenv("ALBEDO_HOME", suite.home)
	preserveLoginState(t, name)
	d := newTUIDriver(t)
	expect := func(want tui.LoginStep) {
		t.Helper()
		if d.App.Login.Step != want {
			t.Fatalf("the wizard is on step %v, want %v\n%s", d.App.Login.Step, want, d.View())
		}
	}

	d.App.Chat.TextArea.SetValue("/accounts")
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepChoose)
	if !slices.ContainsFunc(d.App.Login.SignIns, func(s daemon.SignIn) bool { return s.Provider == "claude" }) {
		t.Fatalf("the daemon offers no claude sign-in to route around: %+v", d.App.Login.SignIns)
	}
	d.Dispatch(tui.PickerSelectMsg{ID: "keys"})
	expect(tui.StepAddKey)
	d.Dispatch(tui.PickerSelectMsg{ID: "add-anthropic"})
	expect(tui.StepName)
	d.App.Login.TextInput.SetValue(name)
	d.Key(tea.KeyEnter)
	// The extension owns its endpoint, so no base url is asked.
	expect(tui.StepAPIKey)
	d.App.Login.TextInput.SetValue(key)
	d.Dispatch(d.Key(tea.KeyEnter))
	expect(tui.StepModels)
	d.Dispatch(tui.PickerSelectMsg{ID: "manual"})
	expect(tui.StepModel)
	d.App.Login.TextInput.SetValue(model)
	d.Dispatch(d.Key(tea.KeyEnter))
	if d.App.State != tui.AppStateChat || d.App.Profiles.Active != name {
		t.Fatalf("the app did not return to chat with %q active: state=%v active=%q\n%s", name, d.App.State, d.App.Profiles.Active, d.View())
	}
	profiles, err := daemon.ProviderProfiles(context.Background(), conn(t))
	if err != nil {
		t.Fatalf("saved config: %v", err)
	}
	want := config.Settings{ProfileName: name, Extension: "claude", Model: model, Protocol: "chat_completions", Rotation: "failover", HasKey: true}
	if got := profiles.Providers[name]; !reflect.DeepEqual(got, want) {
		t.Fatalf("config.json kept %+v, want %+v", got, want)
	}
	held, err := daemon.GetSettings(context.Background(), conn(t))
	if err != nil || !slices.Contains(held.Credentials.Providers, name) {
		t.Fatalf("the daemon holds no key for %q: %+v %v", name, held, err)
	}

	// Re-selecting the key profile saves at once rather than signing in.
	d.App.Chat.TextArea.SetValue("/login " + name)
	d.Dispatch(d.Key(tea.KeyEnter))
	if d.App.State != tui.AppStateChat || d.App.Profiles.Active != name {
		t.Fatalf("re-selecting %q left state=%v step=%v\n%s", name, d.App.State, d.App.Login.Step, d.View())
	}
}
