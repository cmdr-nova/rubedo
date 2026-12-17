package tuishots

import (
	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

// TypedKeys is the keystrokes that type text into a picker.
func TypedKeys(text string) []tea.Msg {
	var keys []tea.Msg
	for _, r := range text {
		keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	return keys
}

func Terms(provider string) daemon.Terms {
	return warningTerms[provider]
}

var warningTerms = map[string]daemon.Terms{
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
