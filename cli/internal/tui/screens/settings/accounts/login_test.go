// The /accounts list against a fake daemon: what sign-out and the rotation
// keys send, and the list's state across a change the daemon refuses and a
// read that fails. The real daemon cannot fail one read on cue, and the Go
// suite has no sign-in fixture to hold several model accounts, so E2E sees
// neither.
package accounts

import (
	"encoding/json"
	"io"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/tuishots"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/testwire"

	"github.com/charmbracelet/x/ansi"

	tea "charm.land/bubbletea/v2"
)

// pinnedKeyLogin is the advanced list showing one key account the work
// profile pins.
func pinnedKeyLogin(t *testing.T, conn *daemon.Connection) Model {
	t.Helper()
	m := loginModel(120, 40)
	m.Conn = conn
	loginKeyAccounts(&m)
	m.advanced = true
	m.backToChoose()
	return m
}

// accountsDaemon is a fake daemon for the fixture accounts: it answers
// reads with them, records each providers patch and deletion, and answers
// a deletion with status. Without listing, every read of /auth fails.
func accountsDaemon(t *testing.T, deleteStatus int, listing bool) (Model, *[]map[string]any, *[]string) {
	t.Helper()
	var patches []map[string]any
	var deleted []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/auth/accounts/"):
			if deleteStatus != http.StatusNoContent {
				testwire.WriteProblem(w, deleteStatus, "account_in_use", "Provider account is referenced by a saved profile.")
				return
			}
			deleted = append(deleted, strings.TrimPrefix(r.URL.Path, "/auth/accounts/"))
			w.WriteHeader(http.StatusNoContent)
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("patch body is not JSON: %s", data)
			}
			patches = append(patches, body)
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "refused by the test")
		case r.URL.Path == "/auth" && !listing:
			testwire.WriteProblem(w, http.StatusServiceUnavailable, "daemon_unavailable", "not now")
		case r.URL.Path == "/auth":
			accounts := []any{}
			for _, a := range accountsFixture() {
				if !slices.Contains(deleted, a.ID) {
					accounts = append(accounts, map[string]any{
						"id": a.ID, "provider": a.Provider, "label": a.Label, "detail": "", "kind": a.Kind, "source": a.Source,
						"endpoint": nil, "limited_until": nil, "email": a.Email, "plan": a.Plan, "needs_sign_in": false, "selected_by_profiles": []string{}, "rotated_by_profiles": []string{},
					})
				}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"providers": []any{}, "accounts": accounts})
		case r.URL.Path == "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	m := accountsModel(120, 40)
	m.Conn = conn
	m.Profiles.ETag = `"providers-1"`
	return m, &patches, &deleted
}

// plainView is what the screen shows, without its styling.
func plainView(m Model) string { return ansi.Strip(m.View()) }

// settleLogin runs cmd and feeds what it returns back to the screen.
func settleLogin(m Model, cmd tea.Cmd) Model {
	for cmd != nil {
		msg := cmd()
		if batch, ok := msg.(tea.BatchMsg); ok {
			for _, c := range batch {
				m = settleLogin(m, c)
			}
			return m
		}
		if msg == nil {
			return m
		}
		m, cmd = m.Update(msg)
	}
	return m
}

func TestAccountsSignOutSaysWhatKeepsRunningAndAsksEvenWhenPinned(t *testing.T) {
	m, _, deleted := accountsDaemon(t, http.StatusNoContent, true)
	m.Accounts[1].SelectedByProfiles = []string{"work"} // pinned: asked anyway
	m.buildChoosePicker()
	focusLoginRow(&m, "acct:work")
	m, _ = pressCtrl(m, 'x')
	if m.Step != StepRemove || !strings.Contains(plainView(m), "Sign out work@studio.io? Claude keeps running on mayer@chernobog.") {
		t.Fatalf("ctrl+x did not ask with the consequence: step %v\n%s", m.Step, plainView(m))
	}
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	m = settleLogin(m, cmd)
	if !reflect.DeepEqual(*deleted, []string{"work"}) || m.Step != StepChoose || m.Status != "Signed out work@studio.io." {
		t.Fatalf("enter did not sign out: deleted %v step %v status %q", *deleted, m.Step, m.Status)
	}

	// The last account of a service says its models stop; esc keeps it.
	m = accountsModel(120, 40)
	focusLoginRow(&m, "acct:gpt")
	m, _ = pressCtrl(m, 'x')
	if !strings.Contains(plainView(m), "ChatGPT models stop working and its setup is removed. Sessions keep their history.") {
		t.Fatalf("the last account's question does not warn:\n%s", plainView(m))
	}
	if m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape}); m.Step != StepChoose || m.confirm.Asking() {
		t.Fatalf("esc did not keep the account: step %v", m.Step)
	}
}

// A provider can lift a limit before the time it named; ctrl+l tells the
// daemon to forget it, and the list shows what the daemon reads back.
func TestAccountsCtrlLClearsALimitTheProviderLiftedEarly(t *testing.T) {
	until := time.Now().Add(2 * time.Hour).UTC().Format(time.RFC3339)
	var cleared []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		account := func(id string) map[string]any {
			limit := any(nil)
			if id == "work" && !slices.Contains(cleared, id) {
				limit = until
			}
			return map[string]any{
				"id": id, "provider": "claude", "label": id + "@studio.io", "detail": "", "kind": "model", "source": "saved",
				"endpoint": nil, "limited_until": limit, "email": nil, "plan": nil, "needs_sign_in": false, "selected_by_profiles": []string{}, "rotated_by_profiles": []string{"claude"},
			}
		}
		switch {
		case r.Method == http.MethodDelete && strings.HasSuffix(r.URL.Path, "/limit"):
			id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/auth/accounts/"), "/limit")
			cleared = append(cleared, id)
			_ = json.NewEncoder(w).Encode(account(id))
		case r.URL.Path == "/auth":
			_ = json.NewEncoder(w).Encode(map[string]any{"providers": []any{}, "accounts": []any{account("me"), account("work")}})
		case r.URL.Path == "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	m := accountsModel(120, 40)
	m.Conn = conn
	m.Accounts[1].LimitedUntil = until
	m.buildChoosePicker()

	// An account with room has no limit to clear.
	focusLoginRow(&m, "acct:me")
	if _, cmd := pressCtrl(m, 'l'); cmd != nil {
		t.Fatalf("ctrl+l on a ready account sent a request")
	}
	focusLoginRow(&m, "acct:work")
	if !strings.Contains(plainView(m), "ctrl+l clears the limit") {
		t.Fatalf("a limited account does not offer ctrl+l:\n%s", plainView(m))
	}
	m, cmd := pressCtrl(m, 'l')
	m = settleLogin(m, cmd)
	if !reflect.DeepEqual(cleared, []string{"work"}) {
		t.Fatalf("ctrl+l cleared %v, want [work]", cleared)
	}
	if a, ok := m.accountByID("work"); !ok || a.LimitedUntil != "" || m.Step != StepChoose {
		t.Fatalf("the list still shows the limit: %+v step %v", a, m.Step)
	}
}

func TestAccountsRefusedSignOutKeepsTheAccountListed(t *testing.T) {
	m, _, _ := accountsDaemon(t, http.StatusConflict, true)
	focusLoginRow(&m, "acct:work")
	m, _ = pressCtrl(m, 'x')
	m.Status = "a line from before the change"
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if m.Step != StepSaving || cmd == nil {
		t.Fatalf("enter did not sign out: step %v", m.Step)
	}
	// The re-read lists the account the daemon still holds.
	m, _ = m.Update(cmd())
	if m.Step != StepChoose || !strings.Contains(m.Error, "referenced by a saved profile") || m.Status != "" {
		t.Fatalf("the refusal is not shown: step %v error %q status %q", m.Step, m.Error, m.Status)
	}
	if !strings.Contains(plainView(m), "work@studio.io") {
		t.Fatalf("the refused account is not listed:\n%s", plainView(m))
	}
}

// Rotation is per service: tab and alt+↓ write one patch giving every
// unpinned profile of the service the same order and mode.
func TestAccountsRotationKeysWriteTheServiceOrder(t *testing.T) {
	m, patches, _ := accountsDaemon(t, http.StatusNoContent, false)
	m.Profiles.Providers["claude-team"] = m.Profiles.Providers["codex"]
	team := m.Profiles.Providers["claude-team"]
	team.Extension, team.AccountIDs = "claude", nil
	m.Profiles.Providers["claude-team"] = team
	m.buildChoosePicker()
	focusLoginRow(&m, "acct:me")

	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if !strings.Contains(plainView(m), "Claude 2 · spread evenly") {
		t.Fatalf("tab did not show the next mode at once:\n%s", plainView(m))
	}
	m = settleLogin(m, cmd)
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyDown, Mod: tea.ModAlt})
	m = settleLogin(m, cmd)

	if len(*patches) != 2 {
		t.Fatalf("want one patch per key, got %v", *patches)
	}
	tab := (*patches)[0]["profiles"].(map[string]any)
	if len(tab) != 2 || !reflect.DeepEqual(tab["claude"], map[string]any{"account_ids": []any{"me", "work"}, "rotation": "spread", "account_id": nil}) || tab["claude-team"] == nil {
		t.Fatalf("tab wrote %v", tab)
	}
	// The re-read failed, so the screen kept the mode it showed.
	down := (*patches)[1]["profiles"].(map[string]any)["claude"]
	if !reflect.DeepEqual(down, map[string]any{"account_ids": []any{"work", "me"}, "rotation": "spread", "account_id": nil}) {
		t.Fatalf("alt+↓ wrote %v", down)
	}
	if !strings.Contains(m.Error, "refused by the test") {
		t.Fatalf("the refused save is not reported: %q", m.Error)
	}
}

// A fresh installation with just an extension-provided login must offer that
// provider by its declared name and start the flow with its wire ID.
func TestFirstRunOffersContributedModelSignIn(t *testing.T) {
	m := accountsModel(65, 12)
	m.Accounts, m.Profiles.Providers = nil, nil
	m.destination = Providers
	m.SignIns = []daemon.SignIn{
		{Provider: "keys", Label: "Garden AI", Kind: "model", Flows: []string{"manual"}},
		{Provider: "bot", Label: "Garden Bot", Kind: "service", Flows: []string{"browser"}},
	}
	m.buildChoosePicker()
	view := plainView(m)
	if !strings.Contains(view, "Garden AI") || strings.Contains(view, "Garden Bot") || !strings.Contains(view, "API key or endpoint") {
		t.Fatalf("unexpected first-run choices:\n%s", view)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if !m.signingInline() || m.Provider != "keys" || m.LoginFlow != "manual" {
		t.Fatalf("selected %q with flow %q in step %v", m.Provider, m.LoginFlow, m.Step)
	}
}

func TestAccountsInlineSignInAsksNothingAndEscGoesBack(t *testing.T) {
	m := accountsModel(120, 40)
	m, _ = m.Update(pickSelectMsg{ID: "add:claude"})
	if m.Step != StepOAuth || m.LoginFlow != "browser" || !m.signingInline() {
		t.Fatalf("adding a Claude account asked a question: step %v flow %q", m.Step, m.LoginFlow)
	}
	view := plainView(m)
	if !strings.Contains(view, "callback URL") || strings.Contains(view, "code or callback URL") || !strings.Contains(view, "enter submit URL") || !strings.Contains(view, "signing in… finish in your browser") || !strings.Contains(view, "esc cancel sign-in") {
		t.Fatalf("the sign-in is not on the list:\n%s", view)
	}
	if m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape}); m.Step != StepChoose || m.inline || m.Status != "sign-in cancelled" {
		t.Fatalf("esc did not cancel back to the list: step %v status %q", m.Step, m.Status)
	}
}

// A Mistral sign-in saves its key with no endpoint, so the profile's own
// applies. Now that a sign-in draft starts from Mistral's endpoint, that key
// must still be offered, and picking it must keep the endpoint.
func TestLoginSignInDraftKeepsEndpointlessKeys(t *testing.T) {
	m := loginModel(120, 40)
	none, other := "", "https://elsewhere.example/v1"
	m.SignIns = append(m.SignIns, daemon.SignIn{Provider: "mistral", Label: "sign in to mistral"})
	m.Accounts = []daemon.Account{
		{Provider: "mistral", ID: "signed-in", Label: "Mistral sign-in", Kind: "key", Source: "saved", Endpoint: &none},
		{Provider: "mistral", ID: "elsewhere", Label: "other endpoint", Kind: "key", Source: "saved", Endpoint: &other},
	}
	m.askProfileName("mistral")
	if m.Draft.BaseURL != "https://api.mistral.ai/v1" {
		t.Fatalf("the sign-in draft has no endpoint: %+v", m.Draft)
	}
	if got := m.credentialAccounts(); len(got) != 1 || got[0].ID != "signed-in" {
		t.Fatalf("the chooser offers %+v, want only the endpointless sign-in key", got)
	}
	m.SelectedAccount = &m.Accounts[0]
	m.TextInput.SetValue("mistral")
	m, _ = m.acceptProfileName()
	if m.Draft.BaseURL != "https://api.mistral.ai/v1" || m.Draft.AccountID == nil || *m.Draft.AccountID != "signed-in" {
		t.Fatalf("pinning the sign-in key lost the endpoint: %+v", m.Draft)
	}
}

func TestLoginFailedReadKeepsTheRows(t *testing.T) {
	m := pinnedKeyLogin(t, &daemon.Connection{})
	before := len(m.Accounts)
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 503, Message: "daemon unavailable"}})
	if len(m.Accounts) != before || len(m.SignIns) == 0 || len(m.Profiles.Providers) == 0 {
		t.Fatalf("a failed read cleared what was shown: %d accounts, %d sign-ins, %d profiles", len(m.Accounts), len(m.SignIns), len(m.Profiles.Providers))
	}
	if m.Error != "daemon unavailable" {
		t.Fatalf("the failed read is not reported: %q", m.Error)
	}
}

// Honcho's device code is confirmed on the provider's site. Treating terminal
// input as a callback sent it to /input and replaced the active poll generation.
func TestDeviceSignInKeepsPollingWhenCodeIsTypedInTerminal(t *testing.T) {
	m := accountsModel(70, 20)
	m.SignIns = append(m.SignIns, daemon.SignIn{Provider: "honcho", Kind: "service", Flows: []string{"browser"}})
	m.signInInline("honcho", "")
	m, _ = m.Update(signInStartedMsg{Gen: m.Generation, ID: "device"})
	gen := m.Generation
	for _, key := range append(tuishots.TypedKeys("ABCD-1234"), tea.KeyPressMsg{Code: tea.KeyEnter}) {
		m, _ = m.Update(key)
	}
	if m.Generation != gen || m.LoginID != "device" || m.TextInput.Value() != "" {
		t.Fatal("terminal input interrupted the pending device sign-in")
	}
}

// The daemon rewrites the profiles when a model sign-in completes: the new
// account joins a profile left without one, or a first profile is created.
// The save that follows named the version this screen read before the
// sign-in, so the daemon refused it, and refused every retry: nothing reads
// the profiles again until the screen is reopened. The real daemon has no
// sign-in fixture, so only a fake can complete one.
func TestLoginSaveAfterSignInNamesTheCurrentProfilesVersion(t *testing.T) {
	var named []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			named = append(named, r.Header.Get("If-Match"))
			if r.Header.Get("If-Match") != `"providers-a"` {
				testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "The resource changed since it was read.")
				return
			}
			_ = json.NewEncoder(w).Encode(testwire.SettingsChange("providers", map[string]any{"default_profile": nil, "profiles": map[string]any{}}))
		case r.URL.Path == "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	account := daemon.Account{Provider: "claude", ID: "acc-2", Label: "second", Kind: "model", Source: "saved"}
	settings := config.Settings{Extension: "claude", Model: "claude-sonnet-4", Protocol: "chat_completions", AccountID: &account.ID}
	save := func(m Model) providerSavedMsg {
		t.Helper()
		saved, ok := m.saveProviderCmd("second", settings)().(providerSavedMsg)
		if !ok {
			t.Fatal("the save did not answer")
		}
		return saved
	}

	m := loginModel(120, 40)
	m.Conn = conn
	m.Profiles.ETag = `"providers-before"`
	m.Provider, m.Name, m.Step, m.LoginID = "claude", "second", StepOAuth, "login-1"
	m, _ = m.Update(signInStatusMsg{Gen: m.Generation, ID: "login-1", State: "complete", Accounts: []daemon.Account{account}})
	if saved := save(m); saved.Err != nil || !slices.Equal(named, []string{`"providers-a"`}) {
		t.Fatalf("the save after a sign-in named %q and answered %v", named, saved.Err)
	}

	// A refused save is not final either: the retry reads the version again.
	named = nil
	m = loginModel(120, 40)
	m.Conn = conn
	m.Profiles.ETag = `"providers-before"`
	m.Name, m.Draft = "second", settings
	refused := save(m)
	if refused.Err == nil {
		t.Fatal("a save naming an old version was accepted")
	}
	m, _ = m.Update(refused)
	if saved := save(m); saved.Err != nil || !slices.Equal(named, []string{`"providers-before"`, `"providers-a"`}) {
		t.Fatalf("the retry named %q and answered %v", named, saved.Err)
	}
}
