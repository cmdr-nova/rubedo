// Package terms renders provider terms warnings in the terminal.
package terms

import (
	"strings"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Warning is the box that warns, before a sign-in or before the first
// message on a profile that uses one, that the provider's terms forbid that
// sign-in outside its own apps. Enter goes on, esc backs out, and every other
// key is ignored.
type Warning struct {
	title string
	// back and proceed are what esc and enter do.
	back, proceed string
	terms         daemon.Terms
	// once says the box will not come back after enter.
	once bool
}

func SignIn(terms daemon.Terms) *Warning {
	return &Warning{terms: terms, title: "/accounts", back: "back", proceed: "sign in anyway"}
}

func FirstMessage(terms daemon.Terms) *Warning {
	return &Warning{terms: terms, title: "first message", back: "edit", proceed: "send", once: true}
}

// Key settles a key press: proceed on enter, closed on esc.
func (b *Warning) Key(msg tea.KeyPressMsg) (proceed, closed bool) {
	switch msg.String() {
	case "enter":
		return true, true
	case "esc", "ctrl+c":
		return false, true
	}
	return false, false
}

// View draws the box at most height rows tall; a short screen loses the
// blank lines first.
func (b *Warning) View(width, height int) []string {
	outer := widgets.DialogWidth(width)
	inner := outer - 6
	box := b.draw(inner, false)
	if len(box)+2 > height {
		box = b.draw(inner, true)
	}
	return widgets.DialogFrame(chrome.SingleLine(b.title), box, outer)
}

func (b *Warning) draw(inner int, tight bool) []string {
	var body []string
	gap := func() {
		if !tight {
			body = append(body, "")
		}
	}
	wrap := func(render func(string) string, text string) {
		for line := range strings.SplitSeq(ansi.Wrap(chrome.PlainText(text), inner, " "), "\n") {
			body = append(body, render(line))
		}
	}
	gap()
	headline := chrome.DefaultStyles.Warning.Bold(true)
	wrap(func(s string) string { return s }, b.terms.About)
	wrap(func(s string) string { return headline.Render(s) }, b.terms.Headline)
	for _, paragraph := range b.terms.Paragraphs {
		gap()
		wrap(func(s string) string { return chrome.DefaultStyles.Muted.Render(s) }, paragraph)
	}
	if b.once {
		gap()
		wrap(func(s string) string { return chrome.DefaultStyles.Faint.Render(s) }, "albedo shows this once per provider.")
	}
	gap()
	hints := chrome.KeyHints(b.Hints()...)
	body = append(body, strings.Repeat(" ", max(0, inner-ansi.StringWidth(hints)))+hints)
	gap()
	return body
}

func (b *Warning) Hints() []chrome.Hint {
	return []chrome.Hint{{Key: "enter", Does: b.proceed}, {Key: "esc", Does: b.back}}
}

func (b *Warning) ID() string { return b.terms.ID }
