// The profile flows of /login decide which profile a save lands on and what
// it sends: a new sign-in profile must not overwrite the one named after its
// provider, an account must be able to start a profile of its own, and
// rename and edit must patch only what they change. The e2e suite cannot
// sign in to a real provider, so these drive the model directly.
package tui

import (
	"albedo/cli/internal/daemon"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// providerPatch is one PATCH /settings?group=providers the fake daemon saw.
type providerPatch struct {
	query, ifMatch string
	body           map[string]any
}

// loginWithDaemon is the fixture login screen talking to a fake daemon that
// records every providers patch and refuses it, so a test reads what was sent.
func loginWithDaemon(t *testing.T) (LoginModel, <-chan providerPatch) {
	t.Helper()
	patches := make(chan providerPatch, 4)
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/auth/keys/") {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = io.WriteString(w, `{"id":"key-test","provider":"openai","label":"test","detail":"ollama.com","kind":"key","source":"saved","endpoint":"https://ollama.com/v1","limited_until":null,"selected_by_profiles":[],"rotated_by_profiles":[]}`)
			return
		}
		if r.Method == http.MethodPatch && r.URL.Path == "/settings" {
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("patch body is not JSON: %s", data)
			}
			patches <- providerPatch{query: r.URL.RawQuery, ifMatch: r.Header.Get("If-Match"), body: body}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"code":"profile_exists","message":"refused by the test"}`))
			return
		}
		w.WriteHeader(http.StatusNotFound)
	})
	m := loginModel(120, 30)
	m.Conn = conn
	m.Profiles.ETag = `"providers-1"`
	return m, patches
}

func pressCtrl(m LoginModel, r rune) (LoginModel, tea.Cmd) {
	return m.Update(tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl})
}

func pressEnter(m LoginModel) (LoginModel, tea.Cmd) {
	return m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
}

func pickerIDs(p loginPick) []string {
	ids := make([]string, len(p.items))
	for i, item := range p.items {
		ids[i] = item.ID
	}
	return ids
}

// One claude profile used to be rebound in silence; the account's chooser
// now offers a new profile beside it.
func TestAccountChooserOffersANewProfileBesideTheOnlyOne(t *testing.T) {
	m := loginModel(120, 30)
	delete(m.Profiles.Providers, "claude-team")
	m.buildChoosePicker()
	m.chooseAccount(m.Accounts[0])
	if m.Step != StepAccountProfile {
		t.Fatalf("one profile skipped the chooser (step %v)", m.Step)
	}
	if ids := pickerIDs(m.ChoosePicker); !slices.Equal(ids, []string{"profile:claude", newProfileRow}) {
		t.Fatalf("the chooser offers %v", ids)
	}
	m, _ = m.Update(PickerSelectMsg{ID: newProfileRow})
	if m.Step != StepProfileName || m.TextInput.Placeholder != "claude-2" {
		t.Fatalf("new profile asked %v with placeholder %q", m.Step, m.TextInput.Placeholder)
	}
	m, _ = pressEnter(m)
	if m.Step != StepOAuthModels || m.Name != "claude-2" || m.Draft.AccountID == nil || *m.Draft.AccountID != "acc-1" {
		t.Fatalf("blank name did not make claude-2 on acc-1: step %v name %q draft %+v", m.Step, m.Name, m.Draft)
	}
	if _, kept := m.Profiles.Providers["claude"]; !kept || m.Profiles.Providers["claude"].AccountID != nil {
		t.Fatal("the existing claude profile changed")
	}
}

func TestAccountWithNoProfileGoesStraightToNamingOne(t *testing.T) {
	m := loginModel(120, 30)
	account := daemon.Account{Provider: "antigravity", ID: "acc-g", Label: "ana@example.com"}
	m.Accounts = append(m.Accounts, account)
	m.chooseAccount(account)
	if m.Step != StepProfileName || m.TextInput.Placeholder != "antigravity" || m.SelectedAccount == nil {
		t.Fatalf("an account with no profile asked %v (placeholder %q)", m.Step, m.TextInput.Placeholder)
	}
}

// A sign-in row names a new profile instead of overwriting the one called
// after its provider, then offers each account, rotation, or another sign-in.
func TestNewSignInProfileSuggestsAFreeNameAndOffersAccounts(t *testing.T) {
	m := loginModel(120, 30)
	m, _ = m.Update(PickerSelectMsg{ID: "signin:claude"})
	if m.Step != StepProfileName || m.TextInput.Placeholder != "claude-2" {
		t.Fatalf("sign-in row asked %v with placeholder %q", m.Step, m.TextInput.Placeholder)
	}
	view := ansi.Strip(m.View())
	if !strings.Contains(view, "profile name") || !strings.Contains(view, "claude-2") {
		t.Fatalf("the name step does not show its question:\n%s", view)
	}

	// Another provider's profile is not taken over.
	m.TextInput.SetValue("work")
	m, _ = pressEnter(m)
	if m.Step != StepProfileName || !strings.Contains(m.Error, "for openai") {
		t.Fatalf("naming an openai profile went on (step %v, error %q)", m.Step, m.Error)
	}

	m.TextInput.SetValue("")
	m, _ = pressEnter(m)
	if m.Step != StepCredential || m.Name != "claude-2" {
		t.Fatalf("the name step went to %v for %q", m.Step, m.Name)
	}
	if ids := pickerIDs(m.ChoosePicker); !slices.Equal(ids, []string{"bind:acc-1", anotherAccount}) {
		t.Fatalf("the credential chooser offers %v", ids)
	}

	m, _ = m.Update(PickerSelectMsg{ID: anotherAccount})
	if m.Step != StepOAuthFlow || m.Name != "claude-2" {
		t.Fatalf("another account did not start a sign-in for claude-2 (step %v, name %q)", m.Step, m.Name)
	}
	m.Step, m.LoginID = StepOAuth, "login-1"
	m, _ = m.Update(signInStatusMsg{ID: "login-1", State: "complete", Gen: m.Generation,
		Accounts: []daemon.Account{{Provider: "claude", ID: "acc-2", Label: "second@example.com"}}})
	if m.Step != StepOAuthModels || m.Name != "claude-2" || m.Draft.AccountID == nil || *m.Draft.AccountID != "acc-2" {
		t.Fatalf("the new account is not bound to claude-2: step %v name %q draft %+v", m.Step, m.Name, m.Draft)
	}
}

func TestRenamePatchesTheProfileNameUnderTheObservedETag(t *testing.T) {
	m, patches := loginWithDaemon(t)
	focusLoginRow(&m, "use:claude")
	if hints := m.hints(); !slices.Contains(hints, hint{"ctrl+r", "rename"}) || !slices.Contains(hints, hint{"ctrl+e", "edit"}) {
		t.Fatalf("a sign-in profile row does not offer rename and edit: %v", hints)
	}
	m, _ = pressCtrl(m, 'r')
	if m.Step != StepRename || m.TextInput.Value() != "claude" {
		t.Fatalf("ctrl+r asked %v starting from %q", m.Step, m.TextInput.Value())
	}

	// An unchanged name changes nothing.
	unchanged, _ := pressEnter(m)
	if unchanged.Step != StepChoose || len(patches) != 0 {
		t.Fatalf("an unchanged name went to %v", unchanged.Step)
	}
	m.TextInput.SetValue("work")
	taken, _ := pressEnter(m)
	if taken.Step != StepRename || !strings.Contains(taken.Error, "already a profile") {
		t.Fatalf("a taken name went to %v (error %q)", taken.Step, taken.Error)
	}

	m.TextInput.SetValue("clod")
	m, cmd := pressEnter(m)
	if m.Step != StepSaving || cmd == nil {
		t.Fatalf("rename did not save (step %v)", m.Step)
	}
	msg := cmd()
	patch := <-patches
	if patch.query != "group=providers" || patch.ifMatch != `"providers-1"` {
		t.Fatalf("rename sent ?%s with If-Match %s", patch.query, patch.ifMatch)
	}
	want := map[string]any{"renames": map[string]any{"claude": "clod"}}
	if got, _ := json.Marshal(patch.body); string(got) != mustJSON(t, want) {
		t.Fatalf("rename sent %s", got)
	}
	m, _ = m.Update(msg)
	if m.Step != StepChoose || m.Error == "" {
		t.Fatalf("a refused rename did not come back to the list with its error (step %v, error %q)", m.Step, m.Error)
	}
}

// Editing a sign-in profile's account saves that profile alone: its model
// stays and the default does not move to it.
func TestEditRebindsTheAccountWithoutTouchingModelOrDefault(t *testing.T) {
	m, patches := loginWithDaemon(t)
	focusLoginRow(&m, "use:claude-team")
	m, _ = pressCtrl(m, 'e')
	if m.Step != StepCredential || !m.Editing {
		t.Fatalf("ctrl+e asked %v", m.Step)
	}
	if item, ok := m.ChoosePicker.Highlighted(); !ok || item.ID != "bind:acc-1" {
		t.Fatalf("the chooser does not start on the profile's current rotation: %+v", item)
	}
	m, cmd := m.Update(PickerSelectMsg{ID: "bind:acc-1"})
	if m.Step != StepSaving || cmd == nil {
		t.Fatalf("choosing an account did not save (step %v)", m.Step)
	}
	cmd()
	patch := <-patches
	if _, moved := patch.body["default_profile"]; moved {
		t.Fatalf("editing moved the default: %v", patch.body)
	}
	profile, _ := patch.body["profiles"].(map[string]any)["claude-team"].(map[string]any)
	if profile["account_id"] != "acc-1" || profile["model"] != "claude-opus-4" || profile["extension"] != "claude" {
		t.Fatalf("editing sent %v", patch.body)
	}
	if len(patch.body["profiles"].(map[string]any)) != 1 {
		t.Fatalf("editing touched other profiles: %v", patch.body)
	}
}

// A profile with a key answers its provider's questions again, for its own
// name, with no name step; with no key account to choose, that is the key entry.
func TestEditOfAKeyProfileOpensCredentialChooser(t *testing.T) {
	m := loginModel(120, 30)
	focusLoginRow(&m, "use:work")
	m, _ = pressCtrl(m, 'e')
	if m.Step != StepAPIKey || !m.Editing || m.Name != "work" {
		t.Fatalf("ctrl+e on a key profile asked %v for %q with %q", m.Step, m.Name, m.TextInput.Value())
	}
}

func TestServiceSignInsKeepTheirOwnSection(t *testing.T) {
	m := loginModel(120, 30)
	m.SignIns = append(m.SignIns, daemon.SignIn{Provider: "colab", Label: "Google Colab", Kind: "service"})
	m.buildChoosePicker()
	for _, item := range m.ChoosePicker.items {
		if item.ID == "signin:colab" && item.section != sectionSignIn {
			t.Fatalf("the service sign-in sits under %q", item.section)
		}
	}
	focusLoginRow(&m, "signin:colab")
	if verb := m.enterVerb(); verb != "sign in" {
		t.Fatalf("enter on a service sign-in is %q", verb)
	}
}

func mustJSON(t *testing.T, value any) string {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestCredentialChooserPinsOrSavesExplicitRotation(t *testing.T) {
	m := loginModel(120, 30)
	m.Provider = "claude"
	m.Name = "claude"
	m.Draft = m.Profiles.Providers["claude"]
	m.chooseCredential()
	_ = m.chooseCredentialRow("bind:acc-1")
	if m.Draft.AccountID == nil || *m.Draft.AccountID != "acc-1" || m.Draft.AccountIDs != nil {
		t.Fatalf("pin did not clear rotation: %+v", m.Draft)
	}
	m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "second"})
	m.CredentialTicks = map[string]bool{"bind:acc-1": true, "bind:acc-2": true}
	_ = m.saveCredentialSelection()
	if len(m.Draft.AccountIDs) != 2 || m.Draft.AccountID != nil {
		t.Fatalf("ticks did not save rotation: %+v", m.Draft)
	}
}

func TestEnvironmentAccountRowsRefuseMutation(t *testing.T) {
	m := loginModel(120, 30)
	m.Accounts = append(m.Accounts, daemon.Account{Provider: "openai", ID: "env:KEY", Label: "$KEY", Kind: "key", Source: "env"})
	m.buildChoosePicker()
	focusLoginRow(&m, "account:1")
	m, _ = m.Update(tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl})
	if !strings.Contains(m.Status, "read-only") {
		t.Fatalf("env removal was not refused: %q", m.Status)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: 'r', Mod: tea.ModCtrl})
	if !strings.Contains(m.Status, "read-only") {
		t.Fatalf("env rename was not refused: %q", m.Status)
	}
}

// Keyboard state cannot be exercised through the daemon HTTP e2e suite.
func TestOneTickPinsTheTickedAccountNotTheCursor(t *testing.T) {
	m := loginModel(120, 30)
	m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "second"})
	m.editCredential("claude-team")
	m, _ = m.Update(tea.KeyPressMsg{Code: ' ', Text: " "})
	focusLoginCredential(&m, "bind:acc-2")
	m, _ = pressEnter(m)
	if m.Draft.AccountID == nil || *m.Draft.AccountID != "acc-1" || len(m.Draft.AccountIDs) != 0 {
		t.Fatalf("one tick pinned cursor instead: %+v", m.Draft)
	}
}

func TestAddedCredentialAsksAndDefaultsToLeavingRotationAlone(t *testing.T) {
	for _, provider := range []string{"openai", "claude"} {
		t.Run(provider, func(t *testing.T) {
			m := loginModel(120, 30)
			m.Draft.Extension, m.Provider, m.Name = provider, provider, "team"
			m.Draft.AccountIDs = []string{"first", "second"}
			m.addedCredential(daemon.Account{ID: "third", Provider: provider, Label: "new"})
			if item, _ := m.ChoosePicker.Highlighted(); m.Step != StepRotationPrompt || item.ID != "no" {
				t.Fatalf("not default no: step %v row %+v", m.Step, item)
			}
			yes := m
			// Enter on the untouched prompt means no, not add.
			m, _ = pressEnter(m)
			if !slices.Equal(m.Draft.AccountIDs, []string{"first", "second"}) || m.Draft.AccountID != nil {
				t.Fatalf("joined silently: %+v", m.Draft)
			}
			yes, _ = yes.Update(tea.KeyPressMsg{Code: tea.KeyDown})
			yes, _ = pressEnter(yes)
			if !slices.Equal(yes.Draft.AccountIDs, []string{"first", "second", "third"}) {
				t.Fatalf("explicit yes failed: %+v", yes.Draft)
			}
			if len(m.Draft.AccountIDs) != 2 {
				t.Fatal("yes changed the original rotation slice")
			}
		})
	}
}

func TestKeyChooserFiltersEndpointsAndAnotherKeyRemainsReachable(t *testing.T) {
	m := loginModel(120, 30)
	loginKeyAccounts(&m)
	other := "https://other.example/v1"
	m.Accounts = append(m.Accounts, daemon.Account{Provider: "openai", ID: "elsewhere", Kind: "key", Endpoint: &other})
	m.editCredential("work")
	if slices.Contains(pickerIDs(m.ChoosePicker), "bind:elsewhere") {
		t.Fatal("key from another endpoint is offered")
	}
	m.toggleCredentialTick()
	focusLoginCredential(&m, "bind:key-2")
	m.toggleCredentialTick()
	focusLoginCredential(&m, anotherAccount)
	m, _ = pressEnter(m)
	if m.Step != StepAPIKey {
		t.Fatalf("another key saved the rotation instead: %v", m.Step)
	}
}
