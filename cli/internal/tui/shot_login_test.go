// The login steps in every state a person sees, for the shot gallery. A plain
// test run draws each state and writes nothing.
package tui

import (
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"time"

	tea "charm.land/bubbletea/v2"
)

func init() {
	registerShots("login",
		shotState{"provider-list", loginShot(nil)},
		shotState{"provider-filter", loginShot(nil, typedKeys("cla")...)},
		shotState{"provider-no-match", loginShot(nil, typedKeys("zzz")...)},
		shotState{"provider-remove-ask", loginShot(nil, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl})},
		shotState{"provider-remove-stray-key", loginShot(nil, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}, tea.KeyPressMsg{Code: 'x', Text: "x"})},
		shotState{"provider-error", loginShot(func(m *LoginModel) { m.Error = "daemon refused the change" })},
		shotState{"first-run", loginEmpty(func(m *LoginModel) { m.SignIns = nil })},
		shotState{"first-run-sign-in-hint", loginEmpty(nil)},
		shotState{"load-failed", loginEmpty(func(m *LoginModel) { m.Error = "daemon connection unavailable" })},
		shotState{"sign-in-flows", loginShot(func(m *LoginModel) {
			login, _ := m.signInFor("claude")
			m.startSignIn(login)
		})},
		shotState{"sign-in-field", loginShot(func(m *LoginModel) {
			m.LoginFields = []daemon.FormField{{Type: "secret", Name: "token", Label: "paste the token", Description: "from the provider's keys page"}}
			m.LoginFieldIndex = 0
			m.nextLoginField()
		})},
		shotState{"account-profile", loginShot(func(m *LoginModel) { m.chooseAccount(m.Accounts[0]) })},
		shotState{"new-profile-name", loginShot(nil, PickerSelectMsg{ID: "signin:claude"})},
		shotState{"new-profile-name-taken", loginShot(func(m *LoginModel) { m.askProfileName("claude") }, append(typedKeys("work"), tea.KeyPressMsg{Code: tea.KeyEnter})...)},
		shotState{"account-new-profile-name", loginShot(func(m *LoginModel) {
			m.chooseAccount(m.Accounts[0])
			*m, _ = m.Update(PickerSelectMsg{ID: newProfileRow})
		})},
		shotState{"credential-chooser", loginShot(func(m *LoginModel) { m.askProfileName("claude") }, tea.KeyPressMsg{Code: tea.KeyEnter})},
		shotState{"credential-edit", loginShot(func(m *LoginModel) { focusLoginRow(m, "use:claude-team") }, tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})},
		shotState{"profile-hints", loginShot(func(m *LoginModel) { focusLoginRow(m, "use:claude") })},
		shotState{"rename", loginShot(func(m *LoginModel) { focusLoginRow(m, "use:claude") }, tea.KeyPressMsg{Code: 'r', Mod: tea.ModCtrl})},
		shotState{"rename-taken", loginShot(func(m *LoginModel) { m.askRename("claude"); m.TextInput.SetValue("work") }, tea.KeyPressMsg{Code: tea.KeyEnter})},
		shotState{"new-profile-row", loginShot(func(m *LoginModel) { focusLoginRow(m, "signin:antigravity") })},
		shotState{"account-service", loginShot(func(m *LoginModel) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "colab", ID: "acc-colab", Label: "ana@valefar", Kind: "service"})
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		shotState{"add-provider-row", loginShot(func(m *LoginModel) { focusLoginRow(m, "add-vertex") })},
		shotState{"profile-signed-out", loginShot(func(m *LoginModel) {
			m.Accounts = nil
			m.buildChoosePicker()
			focusLoginRow(m, "use:claude")
		})},
		shotState{"api-key", loginShot(func(m *LoginModel) { m.askAPIKey() }, typedKeys("sk-live-abc123")...)},
		shotState{"api-key-error", loginShot(func(m *LoginModel) {
			m.askAPIKey()
			m.Error = "Enter an API key without spaces or control characters."
		})},
		shotState{"anthropic-gateway-row", loginShot(func(m *LoginModel) { focusLoginRow(m, "add-anthropic-api") })},
		shotState{"anthropic-gateway-endpoint", loginShot(func(m *LoginModel) {
			p, _ := customProviderByID("add-anthropic-api")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askEndpoint()
		})},
		shotState{"anthropic-gateway-token", loginShot(func(m *LoginModel) {
			p, _ := customProviderByID("add-anthropic-api")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askAPIKey()
		}, typedKeys("gateway-secret-token")...)},
		shotState{"base-url", loginShot(func(m *LoginModel) { m.Name = "work"; m.askEndpoint() })},
		shotState{"project", loginShot(func(m *LoginModel) {
			m.Draft.Extension = "vertex"
			m.Name = "vertex"
			m.askProject()
		})},
		shotState{"protocol", loginShot(func(m *LoginModel) {
			m.enterStep(StepProtocol)
			m.buildProtocolPicker()
		})},
		shotState{"browser-wait", loginShot(func(m *LoginModel) {
			m.enterStep(StepOAuth)
			m.Status = "waiting for the browser…"
			m.SignInURL = "https://login.example/authorize?client_id=albedo&state=7f3c"
			m.LoginInstructions = "Finish signing in in your browser."
		})},
		shotState{"browser-wait-long", loginShot(func(m *LoginModel) {
			m.enterStep(StepOAuth)
			m.Status = "waiting for the browser…"
			m.SignInURL = "https://auth.example.com/oauth2/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openai+profile+email+offline_access&code_challenge=Zk3pQ9vXn2LrTfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW&code_challenge_method=S256&state=7f3c9a1e"
			m.LoginInstructions = "Finish signing in in your browser."
		})},
		shotState{"instructions-url-long", loginShot(func(m *LoginModel) {
			m.enterStep(StepOAuth)
			m.LoginFlow = "manual"
			m.Status = "waiting for the pasted code"
			m.LoginInstructions = "Open https://auth.example.com/oauth2/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openai+profile+email+offline_access&code_challenge=Zk3pQ9vXn2LrTfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW&code_challenge_method=S256&state=7f3c9a1e and enter ABCD-1234."
		})},
		shotState{"manual-code", loginShot(func(m *LoginModel) {
			m.enterStep(StepOAuth)
			m.LoginFlow = "manual"
			m.Status = "waiting for the pasted code"
			m.LoginInstructions = "Open https://login.example/device and enter ABCD-1234."
		})},
		shotState{"models", loginShot(func(m *LoginModel) {
			m.enterStep(StepModels)
			*m, _ = m.Update(loginModelsLoadedMsg{Gen: m.Generation, Models: []string{"gpt-5", "gpt-5-mini", "gpt-4.1"}})
		})},
		shotState{"models-loading", loginShot(func(m *LoginModel) { m.enterStep(StepModels) })},
		shotState{"models-note", loginShot(func(m *LoginModel) {
			m.enterStep(StepModels)
			*m, _ = m.Update(loginModelsLoadedMsg{Gen: m.Generation, Note: "No matching models in models.dev. Enter a model ID manually."})
		})},
		shotState{"saving", loginShot(func(m *LoginModel) { m.enterStep(StepSaving) })},
		shotState{"provider-error-long", loginShot(func(m *LoginModel) {
			m.Error = "Model settings error: the daemon refused the profile because its settings changed while this screen was open; re-read the settings and try again."
		})},
		shotState{"api-key-long", loginShot(func(m *LoginModel) { m.askAPIKey() }, typedKeys("sk-proj-Q7vX2mLr9TfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW0tMlYxF")...)},
		shotState{"base-url-long", loginShot(func(m *LoginModel) { m.Name = "work"; m.askEndpoint() }, typedKeys("https://gateway.internal.example.com/openai/deployments/team-research/v1")...)},
		shotState{"browser-failed", loginShot(func(m *LoginModel) {
			m.enterStep(StepOAuth)
			m.LoginID = "login-1"
			m.SignInURL = "https://login.example/authorize?client_id=albedo&state=7f3c"
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "failed", Message: "The sign-in was denied in the browser (access_denied)."})
		})},
		shotState{"chooser-none-ticked", loginShot(func(m *LoginModel) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "ana@example.com", Detail: "Pro plan"})
			m.editCredential("claude-team")
		})},
		shotState{"chooser-two-ticked", loginShot(func(m *LoginModel) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "ana@example.com", Detail: "Pro plan"})
			m.editCredential("claude-team")
			m.toggleCredentialTick()
			focusLoginCredential(m, "bind:acc-2")
			m.toggleCredentialTick()
		})},
		shotState{"key-chooser-one-ticked", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.editCredential("work")
			m.toggleCredentialTick()
		})},
		shotState{"key-accounts", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		shotState{"env-row-highlighted", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:3")
		})},
		shotState{"limited-key", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.Accounts[1].LimitedUntil = time.Now().Add(time.Hour).Format(time.RFC3339)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		shotState{"rotation-prompt", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID = nil
			s.AccountIDs = []string{"key-1", "key-2"}
			m.Profiles.Providers["work"] = s
			m.editCredential("work")
			m.addedCredential(daemon.Account{Provider: "openai", ID: "key-3", Label: "new team key", Kind: "key"})
		})},
		shotState{"rename-account", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'r')
		})},
		shotState{"remove-account-in-rotation-confirm", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.Accounts[1].RotatedByProfiles = []string{"work", "backup"}
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'd')
		})},
		shotState{"account-pinned", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.Accounts[1].SelectedByProfiles = []string{"work"}
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'd')
		})},
		shotState{"remove-refused", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.Accounts[1].SelectedByProfiles = []string{"work"}
			listed := daemon.SignIns{Logins: m.SignIns, Accounts: m.Accounts}
			m.Removing = removal{Kind: "account", Provider: "openai", ID: "key-1", Label: "team"}
			m.enterStep(StepSaving)
			refused := &daemon.APIError{StatusCode: 409, Code: "account_in_use", Message: "Provider account is referenced by a saved profile."}
			*m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Mutation: true, Loaded: true, Listed: listed, Err: refused})
			focusLoginRow(m, "account:1")
		})},
		shotState{"profile-pane-rotating", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID, s.AccountIDs = nil, []string{"key-1", "key-2"}
			m.Profiles.Providers["work"] = s
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		shotState{"profile-pane-pinned", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		shotState{"profile-pane-plain", loginShot(func(m *LoginModel) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID, s.HasKey = nil, false
			m.Profiles.Providers["work"] = s
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		shotState{"removing", loginShot(func(m *LoginModel) {
			m.Removing = removal{Kind: "account", Label: "mayer@chernobog"}
			m.enterStep(StepSaving)
		})},
	)
}

// loginModel is the login screen at a terminal size, listing the fixture
// providers, accounts and sign-ins it would list from the daemon.
func loginModel(width, height int) LoginModel {
	m := NewLoginModel(&daemon.Connection{}, "", nil)
	m.SetSize(width, height)
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{
		"work":        {Extension: "openai", Model: "gpt-5", BaseURL: "https://api.openai.com/v1", Protocol: "responses", HasKey: true},
		"claude":      {Extension: "claude", Model: "claude-sonnet-4", Protocol: "chat_completions"},
		"claude-team": {Extension: "claude", Model: "claude-opus-4", Protocol: "chat_completions"},
	}}
	listed := daemon.SignIns{
		Logins: []daemon.SignIn{
			{Provider: "claude", Label: "Claude", Detail: "console billing or your subscription", Protocol: "chat_completions", Flows: []string{"browser", "manual"}},
			{Provider: "antigravity", Label: "Antigravity", Detail: "Google account", Flows: []string{"browser"}},
		},
		Accounts: []daemon.Account{{Provider: "claude", ID: "acc-1", Label: "mayer@chernobog", Detail: "Max plan"}},
	}
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return m
}

// loginEmpty is the first-run login: nothing saved, so it offers provider types.
func loginEmpty(setup func(*LoginModel)) func(width, height int) string {
	return func(width, height int) string {
		m := NewLoginModel(&daemon.Connection{}, "", nil)
		m.SetSize(width, height)
		m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: daemon.SignIns{Logins: []daemon.SignIn{{Provider: "claude", Label: "Claude"}}}, Profiles: &config.Profiles{}})
		if setup != nil {
			setup(&m)
		}
		m.buildChoosePicker()
		return m.View()
	}
}

// enterStep moves the screen to a step the way a real transition does, so its
// input is sized for the question it now asks.
func (m *LoginModel) enterStep(step LoginStep) {
	m.Step = step
	m.SetSize(m.Width, m.Height)
}

// loginShot draws the login screen after setup and keys.
func loginShot(setup func(*LoginModel), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := loginModel(width, height)
		if setup != nil {
			setup(&m)
		}
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func loginKeyAccounts(m *LoginModel) {
	endpoint := "https://api.openai.com/v1"
	m.Accounts = append(m.Accounts,
		daemon.Account{Provider: "openai", ID: "key-1", Label: "team", Detail: "api.openai.com", Kind: "key", Source: "saved", Endpoint: &endpoint},
		daemon.Account{Provider: "openai", ID: "key-2", Label: "backup", Detail: "api.openai.com", Kind: "key", Source: "saved", Endpoint: &endpoint},
		daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env", Endpoint: &endpoint},
	)
	s := m.Profiles.Providers["work"]
	s.AccountID = &m.Accounts[1].ID
	m.Profiles.Providers["work"] = s
}
