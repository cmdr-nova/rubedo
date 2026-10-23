package tui

import (
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"cmp"
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
)

// The rows of the profile and credential choosers that are not a profile or
// an account.
const (
	newProfileRow   = "new"
	rotateRow       = "rotate"
	anotherAccount  = "signin"
	accountRowStart = "bind:"
)

// signInDraft is a new profile for a sign-in provider, before it has an
// account or a model.
func signInDraft(provider string) config.Settings {
	return config.Settings{Extension: provider, Protocol: providerProtocol(provider)}
}

// profilesOf lists, by name, the profiles an extension runs.
func (m LoginModel) profilesOf(extension string) []string {
	var names []string
	for name, profile := range m.Profiles.Providers {
		if cmp.Or(profile.Extension, "openai") == extension {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	return names
}

// freeName is the first profile name nothing has taken: the provider's own,
// then provider-2, provider-3, and so on.
func (m LoginModel) freeName(provider string) string {
	name := provider
	for n := 2; ; n++ {
		if _, taken := m.Profiles.Providers[name]; !taken {
			return name
		}
		name = provider + "-" + strconv.Itoa(n)
	}
}

// askProfileName starts a new profile for a sign-in provider by asking its
// name, offering a free one. SelectedAccount, when set, is the account it
// signs in with; otherwise the next step asks.
func (m *LoginModel) askProfileName(provider string) tea.Cmd {
	m.Provider = provider
	m.Name = ""
	m.Draft = signInDraft(provider)
	m.Editing = false
	m.Error = ""
	m.Step = StepProfileName
	m.TextInput.Placeholder = m.freeName(provider)
	return m.promptInput("", false)
}

// acceptProfileName takes the new profile's name. Blank takes the offered
// one; a profile of the same provider by that name is updated, and one of
// another provider is refused rather than turned into this one.
func (m LoginModel) acceptProfileName() (LoginModel, tea.Cmd) {
	m.TextInput.SetCursor(0)
	name, err := config.ValidateProviderName(cmp.Or(strings.TrimSpace(m.TextInput.Value()), m.TextInput.Placeholder))
	if err != nil {
		return m.fail(err.Error())
	}
	if saved, known := m.Profiles.Providers[name]; known {
		if extension := cmp.Or(saved.Extension, "openai"); extension != m.Provider {
			return m.fail(fmt.Sprintf("%s is already a profile for %s; choose another name", name, extension))
		}
		m.Draft = saved
	}
	m.Name = name
	m.Error = ""
	if m.SelectedAccount != nil {
		m.Draft.AccountID = &m.SelectedAccount.ID
		return m, m.askSignInModel()
	}
	return m, m.chooseCredential()
}

// chooseCredential asks which account the profile Name signs in with: one
// of the provider's signed-in accounts, a rotation of all of them, or one
// signed in now. With no account yet it signs in straight away.
func (m *LoginModel) chooseCredential() tea.Cmd {
	login, _ := m.signInFor(m.Provider)
	accounts := slices.DeleteFunc(m.accountsFor(m.Provider), func(account daemon.Account) bool { return account.Kind == "service" })
	if len(accounts) == 0 {
		return m.startSignIn(login)
	}
	// A saved profile marks the account it uses now.
	_, saved := m.Profiles.Providers[m.Name]
	current := rotateRow
	if m.Draft.AccountID != nil {
		current = accountRowStart + *m.Draft.AccountID
	}
	items := make([]loginItem, 0, len(accounts)+2)
	for _, account := range accounts {
		items = append(items, loginItem{
			ID:     accountRowStart + account.ID,
			Label:  account.Label,
			Detail: account.Detail,
			lead:   DefaultStyles.Success.Render("●"),
			facts:  m.accountFacts(account),
			note:   "enter signs " + m.Name + " in as " + account.Label + " alone",
		})
	}
	items = append(items,
		loginItem{
			ID:     rotateRow,
			Label:  "rotate between accounts",
			Detail: fmt.Sprintf("every signed-in %s account", m.Provider),
			lead:   DefaultStyles.Muted.Render("↻"),
			facts:  []loginFact{{"accounts", strconv.Itoa(len(accounts))}},
			note:   "enter lets the daemon pick an account per session and move on when one is limited or signed out",
		},
		loginItem{
			ID:     anotherAccount,
			Label:  "another account",
			Detail: "sign in to " + login.Label + " now",
			lead:   DefaultStyles.Muted.Render("+"),
			note:   "enter signs a new account in through the daemon and uses it for " + m.Name,
		},
	)
	initial := items[0].ID
	if saved || m.Draft.AccountID != nil {
		initial = current
	}
	if i := slices.IndexFunc(items, func(item loginItem) bool { return item.ID == current }); saved && i >= 0 {
		items[i].tag = DefaultStyles.Muted.Render("current")
	}
	m.Step = StepCredential
	m.ChoosePicker = newLoginPick("account for "+m.Name, items, initial, m.Width, m.Height)
	return m.ChoosePicker.Init()
}

// chooseCredentialRow acts on a row of the credential chooser.
func (m *LoginModel) chooseCredentialRow(id string) tea.Cmd {
	switch {
	case id == anotherAccount:
		login, _ := m.signInFor(m.Provider)
		return m.startSignIn(login)
	case id == rotateRow:
		m.Draft.AccountID = nil
	case strings.HasPrefix(id, accountRowStart):
		account := strings.TrimPrefix(id, accountRowStart)
		m.Draft.AccountID = &account
	default:
		return nil
	}
	return m.credentialChosen()
}

// credentialChosen moves on once the profile's account is settled: an edit
// saves it, a new profile asks for its model.
func (m *LoginModel) credentialChosen() tea.Cmd {
	if m.Editing {
		m.Step = StepSaving
		return m.saveProviderCmd(m.Name, m.Draft)
	}
	return m.askSignInModel()
}

// askSignInModel lists the models the sign-in provider offers.
func (m *LoginModel) askSignInModel() tea.Cmd {
	m.Catalog = nil
	m.CatalogNote = ""
	m.Step = StepOAuthModels
	m.Generation = nextPageGeneration()
	return m.fetchCatalogCmd(m.Draft.Extension, "", m.Generation)
}

// highlightedProfile is the saved profile under the list's cursor.
func (m LoginModel) highlightedProfile() (string, bool) {
	item, ok := m.ChoosePicker.Highlighted()
	if !ok {
		return "", false
	}
	name, ok := strings.CutPrefix(item.ID, "use:")
	if _, saved := m.Profiles.Providers[name]; !ok || !saved {
		return "", false
	}
	return name, true
}

// editable reports a profile whose credential /login can change: a sign-in
// profile's account, or the endpoint and key of one set up by hand.
func (m LoginModel) editable(name string) bool {
	settings := m.Profiles.Providers[name]
	extension := cmp.Or(settings.Extension, "openai")
	if _, signIn := m.signInFor(extension); signIn && !hasKey(settings) {
		return true
	}
	return slices.ContainsFunc(customProviders, func(p customProvider) bool { return p.Extension == extension })
}

// editCredential changes how a saved profile signs in, keeping its model and
// leaving the default alone: a sign-in profile picks its account again, one
// with a key answers its provider's questions again.
func (m *LoginModel) editCredential(name string) tea.Cmd {
	settings := m.Profiles.Providers[name]
	settings.Extension = cmp.Or(settings.Extension, "openai")
	m.Name, m.Draft, m.Provider = name, settings, settings.Extension
	m.Editing = true
	m.SelectedAccount = nil
	m.Error = ""
	if _, signIn := m.signInFor(settings.Extension); signIn && !hasKey(settings) {
		return m.chooseCredential()
	}
	return m.askEndpoint()
}

// askRename asks for a profile's new name, starting from the one it has.
func (m *LoginModel) askRename(name string) tea.Cmd {
	m.Name = name
	m.Error = ""
	m.Step = StepRename
	m.TextInput.Placeholder = ""
	return m.promptInput(name, false)
}

// acceptRename renames the profile, or goes back to the list when the name
// did not change.
func (m LoginModel) acceptRename() (LoginModel, tea.Cmd) {
	m.TextInput.SetCursor(0)
	to, err := config.ValidateProviderName(m.TextInput.Value())
	if err != nil {
		return m.fail(err.Error())
	}
	if to == m.Name {
		m.Error = ""
		return m, m.backToChoose()
	}
	if _, taken := m.Profiles.Providers[to]; taken {
		return m.fail(to + " is already a profile; choose another name")
	}
	m.Error = ""
	m.Step = StepSaving
	from, etag := m.Name, m.Profiles.ETag
	return m, m.reloadCmd(func(ctx context.Context) error {
		return daemon.RenameProvider(ctx, m.Conn, from, to, etag)
	})
}
