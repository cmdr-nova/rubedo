// The /accounts list in every state the design covers, for the shot
// gallery. A plain test run draws each state and writes nothing.
package tui

import (
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"time"

	tea "charm.land/bubbletea/v2"
)

func init() {
	registerShots("accounts",
		shotState{"today", accountsShot(func(m *LoginModel) {
			m.Accounts = []daemon.Account{{Provider: "claude", ID: "real", Label: "Claude Pro/Max", Plan: "Max", Kind: "model", Source: "saved"}}
			m.Profiles.Providers = map[string]config.Settings{"claude": {Extension: "claude", Model: "claude-opus-4-5", Protocol: "chat_completions"}}
		})},
		shotState{"rotating", accountsShot(nil)},
		shotState{"rotating-spread", accountsShot(nil, tea.KeyPressMsg{Code: tea.KeyTab})},
		shotState{"rotating-second", accountsShot(func(m *LoginModel) { focusLoginRow(m, "acct:work") })},
		shotState{"signing-in", accountsShot(func(m *LoginModel) {
			m.Accounts = m.Accounts[:1:1]
			m.Accounts = append(m.Accounts, accountsFixture()[2])
			startInline(m, "claude", "")
		})},
		shotState{"signing-in-new-service", accountsShot(func(m *LoginModel) { startInline(m, "antigravity", "") })},
		shotState{"signing-in-code-typed", accountsShot(func(m *LoginModel) { startInline(m, "claude", "") }, typedKeys("4/0AbCdEf-code")...)},
		shotState{"signing-in-failed", accountsShot(func(m *LoginModel) {
			startInline(m, "claude", "")
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "failed", Message: "The sign-in was denied in the browser (access_denied)."})
		})},
		shotState{"signed-in", accountsShot(func(m *LoginModel) {
			startInline(m, "claude", "")
			added := daemon.Account{Provider: "claude", ID: "new", Label: "ana@valefar.dev", Plan: "Pro", Kind: "model", Source: "saved"}
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "complete", Accounts: []daemon.Account{added}})
		})},
		shotState{"sign-out-confirm", accountsShot(func(m *LoginModel) { focusLoginRow(m, "acct:work") }, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})},
		shotState{"sign-out-last", accountsShot(func(m *LoginModel) { focusLoginRow(m, "acct:gpt") }, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})},
		shotState{"sign-out-failed", accountsShot(func(m *LoginModel) {
			focusLoginRow(m, "acct:gpt")
			*m, _ = pressCtrl(*m, 'x')
			m.Error = "daemon connection unavailable"
		})},
		shotState{"signing-out", accountsShot(func(m *LoginModel) {
			focusLoginRow(m, "acct:work")
			*m, _ = pressCtrl(*m, 'x')
			m.Step, m.listBusy = StepSaving, "signing out work@studio.io…"
		})},
		shotState{"all-limited", accountsShot(func(m *LoginModel) {
			m.Accounts[0].LimitedUntil = soon(40 * time.Minute)
		})},
		shotState{"needs-sign-in", accountsShot(func(m *LoginModel) { m.Accounts[0].NeedsSignIn = true })},
		shotState{"sign-in-again", accountsShot(func(m *LoginModel) {
			m.Accounts[0].NeedsSignIn = true
			startInline(m, "claude", "me")
		})},
		shotState{"api-keys", accountsShot(func(m *LoginModel) {
			or, ms := "https://openrouter.ai/api/v1", "https://api.mistral.ai/v1"
			m.Accounts = append(m.Accounts[:1:1], m.Accounts[2],
				daemon.Account{Provider: "openai", ID: "or", Label: "openrouter-main", Kind: "key", Source: "saved", Endpoint: &or},
				daemon.Account{Provider: "mistral", ID: "ms", Label: "mistral", Kind: "key", Source: "saved", Endpoint: &ms},
				daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env"},
			)
			m.buildChoosePicker()
			focusLoginRow(m, "acct:or")
		})},
		shotState{"api-key-env", accountsShot(func(m *LoginModel) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env"})
			m.buildChoosePicker()
			focusLoginRow(m, "acct:env:OPENAI_API_KEY")
		})},
		shotState{"add-row", accountsShot(func(m *LoginModel) { focusLoginRow(m, "add:claude") })},
		shotState{"more-row", accountsShot(func(m *LoginModel) { focusLoginRow(m, "more:antigravity") })},
		shotState{"key-providers", accountsShot(nil, PickerSelectMsg{ID: rowKeys})},
		shotState{"advanced-row", accountsShot(func(m *LoginModel) { focusLoginRow(m, "advanced") })},
		shotState{"advanced-open", accountsShot(func(m *LoginModel) { *m, _ = m.Update(PickerSelectMsg{ID: rowAdvanced}) })},
		shotState{"tool-sign-ins", accountsShot(func(m *LoginModel) {
			m.SignIns = append(m.SignIns, daemon.SignIn{Provider: "colab", Label: "Google Colab", Detail: "notebooks for tools", Kind: "service"})
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "colab", ID: "colab-1", Label: "ana@valefar", Kind: "service", Source: "saved"})
			m.buildChoosePicker()
			focusLoginRow(m, "acct:colab-1")
		})},
		shotState{"filter", accountsShot(nil, typedKeys("studio")...)},
		shotState{"rotation-saved", accountsShot(func(m *LoginModel) {
			m.Status = "Claude: spread evenly. Each new session or agent starts on the next account and stays there."
		})},
		shotState{"error", accountsShot(func(m *LoginModel) {
			m.Error = "daemon refused the change: the settings changed while this screen was open"
		})},
		shotState{"first-run", accountsFirstRun(nil)},
		shotState{"first-run-other", accountsFirstRun(func(m *LoginModel) { m.firstCursor = 3 })},
		shotState{"first-run-error", accountsFirstRun(func(m *LoginModel) { m.Error = "daemon connection unavailable" })},
		shotState{"loading", func(width, height int) string {
			m := NewLoginModel(&daemon.Connection{}, "", nil)
			m.SetSize(width, height)
			return m.View()
		}},
	)
}

func soon(d time.Duration) string { return time.Now().Add(d).Format(time.RFC3339) }

// accountsFixture is two Claude accounts, the second limited, and one
// ChatGPT account.
func accountsFixture() []daemon.Account {
	return []daemon.Account{
		{Provider: "claude", ID: "me", Label: "mayer@chernobog", Email: "mayer@chernobog", Plan: "Max", Kind: "model", Source: "saved", RotatedByProfiles: []string{"claude"}},
		{Provider: "claude", ID: "work", Label: "work@studio.io", Email: "work@studio.io", Plan: "Pro", Kind: "model", Source: "saved", LimitedUntil: soon(2 * time.Hour), RotatedByProfiles: []string{"claude"}},
		{Provider: "codex", ID: "gpt", Label: "regent@hey.com", Plan: "Pro", Kind: "model", Source: "saved"},
	}
}

// accountsSignIns are the sign-ins the daemon offers in the fixtures.
func accountsSignIns() []daemon.SignIn {
	return []daemon.SignIn{
		{Provider: "claude", Label: "Claude", Detail: "console billing or your subscription", Flows: []string{"browser", "manual"}},
		{Provider: "codex", Label: "ChatGPT", Detail: "ChatGPT Plus or Pro", Flows: []string{"browser"}},
		{Provider: "antigravity", Label: "Antigravity", Detail: "Google account", Flows: []string{"browser"}},
	}
}

// accountsModel is /accounts at a terminal size, listing the fixtures.
func accountsModel(width, height int) LoginModel {
	m := NewLoginModel(&daemon.Connection{}, "", nil)
	m.SetSize(width, height)
	profiles := config.Profiles{Active: "claude", Providers: map[string]config.Settings{
		"claude": {Extension: "claude", Model: "claude-opus-4-5", Protocol: "chat_completions", AccountIDs: []string{"me", "work"}, Rotation: "failover"},
		"codex":  {Extension: "codex", Model: "gpt-5-codex", Protocol: "responses"},
	}}
	listed := daemon.SignIns{Logins: accountsSignIns(), Accounts: accountsFixture()}
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return m
}

// startInline puts a sign-in in flight on the list, as if the daemon had
// answered with its link.
func startInline(m *LoginModel, provider, account string) {
	m.openBrowser = func(string) {}
	m.signInInline(provider, account)
	*m, _ = m.Update(signInStartedMsg{Gen: m.Generation, ID: "login-1", ETag: `"l1"`, URL: "https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&state=7f3c"})
}

// accountsShot draws /accounts after setup and keys.
func accountsShot(setup func(*LoginModel), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := accountsModel(width, height)
		if setup != nil {
			setup(&m)
			m.buildChoosePicker()
		}
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// accountsFirstRun is /accounts with nothing signed in and no setup.
func accountsFirstRun(setup func(*LoginModel)) func(width, height int) string {
	return func(width, height int) string {
		m := NewLoginModel(&daemon.Connection{}, "", nil)
		m.SetSize(width, height)
		m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: daemon.SignIns{Logins: accountsSignIns(), Accounts: []daemon.Account{}}, Profiles: &config.Profiles{Providers: map[string]config.Settings{}}})
		if setup != nil {
			setup(&m)
		}
		return m.View()
	}
}
