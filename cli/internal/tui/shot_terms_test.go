// The terms warning in every state a person sees, for the shot gallery.
package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

var shotTerms = map[string]daemon.Terms{
	"claude": {
		ID:       "terms:claude",
		About:    "Claude - Pro or Max subscription",
		Headline: "Anthropic treats this sign-in as a terms violation",
		Paragraphs: []string{
			"albedo signs in through Claude Code's OAuth client and sends its requests as Claude Code. Anthropic's terms keep Pro and Max subscriptions to Claude Code and Anthropic's own apps.",
			"We haven't found any documented bans for this. A Console API key is allowed and avoids the question.",
		},
	},
	"antigravity": {
		ID:       "terms:antigravity",
		About:    "Antigravity - Google account",
		Headline: "Google treats this sign-in as a terms violation",
		Paragraphs: []string{
			"albedo signs in through Antigravity's own OAuth client, so Google sees Antigravity rather than albedo. Google's terms forbid using that sign-in from a third-party harness.",
			"There are documented Antigravity bans for this. Documented bans removed Antigravity access and not the whole Google account.",
		},
	},
}

func init() {
	enter, esc := tea.KeyPressMsg{Code: tea.KeyEnter}, tea.KeyPressMsg{Code: tea.KeyEscape}
	tuishots.Register("terms",
		tuishots.State{Name: "sign-in-antigravity", View: termsSignInShot("antigravity")},
		tuishots.State{Name: "sign-in-claude", View: termsSignInShot("claude")},
		tuishots.State{Name: "sign-in-stray-key", View: termsSignInShot("claude", tea.KeyPressMsg{Code: 'x', Text: "x"})},
		tuishots.State{Name: "sign-in-anyway", View: termsSignInShot("claude", enter)},
		tuishots.State{Name: "sign-in-back", View: termsSignInShot("claude", esc)},
		tuishots.State{Name: "first-message", View: termsMessageShot("claude")},
		tuishots.State{Name: "first-message-antigravity", View: termsMessageShot("antigravity")},
		tuishots.State{Name: "first-message-edit", View: termsMessageShot("claude", esc)},
		tuishots.State{Name: "first-message-api-key", View: termsMessageShot("claude-console")},
	)
}

// termsSignInShot starts provider's sign-in on the fixture login screen, whose
// sign-in carries its terms, then presses keys.
func termsSignInShot(provider string, keys ...tea.Msg) func(width, height int) string {
	return loginShot(func(m *LoginModel) {
		login, _ := m.signInFor(provider)
		terms := shotTerms[provider]
		login.Terms = &terms
		m.startSignIn(login)
	}, keys...)
}

// termsMessageShot sends a first message on profile, a subscription profile
// unless it is claude-console, then presses keys.
func termsMessageShot(profile string, keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		session := daemon.Session{ID: "a", Title: "upload retries", Workspace: shotHere, Model: "claude-opus-5-5", Provider: profile}
		settings := daemon.Settings{Profiles: config.Profiles{Active: profile, Providers: map[string]config.Settings{
			"claude":         {Extension: "claude", Model: "claude-opus-5-5", Protocol: "chat_completions"},
			"claude-console": {Extension: "claude", Model: "claude-opus-5-5", Protocol: "chat_completions", HasKey: true},
			"antigravity":    {Extension: "antigravity", Model: "gemini-3.5-pro", Protocol: "chat_completions"},
		}}}
		app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Settings: settings, Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
		defer app.Chat.Close()
		app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
		app.Chat.Status.Idle = true
		for _, provider := range []string{"claude", "antigravity"} {
			terms := shotTerms[provider]
			app.signIns = append(app.signIns, daemon.SignIn{Provider: provider, Terms: &terms})
		}
		var cmds []tea.Cmd
		app.Chat.submitInput("refactor the upload retry loop so it backs off", &cmds)
		for _, key := range keys {
			app.Client.Update(key)
		}
		return app.Client.View().Content
	}
}
