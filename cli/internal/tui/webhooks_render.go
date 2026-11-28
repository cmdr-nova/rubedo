package tui

import (
	"albedo/cli/internal/terminalui"
	"cmp"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/tui/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// Page draws the list beside the highlighted hook's detail. The form and the
// secret shown once take the list's place, and a question takes the footer.
func (m WebhooksPageModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m WebhooksPageModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	frame := m.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/webhooks"), chrome.DefaultStyles.Faint.Render("agent access "+onOff(m.AgentManagement)), m.footer(render, max(1, m.Width)))
	switch {
	case m.Reveal != nil:
		frame.Filter, frame.Detail, frame.List = "", nil, m.revealRows
	case m.Form != nil:
		frame.Filter, frame.Detail, frame.List = "", nil, func(w, h int) []string { return m.formRows(w, h, frame.Pick) }
	case !m.Loaded || len(m.Hooks) == 0:
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, _ int) []string { return m.guide(width) }
	}
	return frame
}

// guide stands in for the list while there is nothing to list: loading, a
// failed load, the extension off, or no hooks yet.
func (m WebhooksPageModel) guide(width int) []string {
	faint := chrome.DefaultStyles.Faint.Render
	switch {
	case m.Loading && !m.Loaded:
		return []string{faint("  loading webhooks…")}
	case !m.Loaded:
		return []string{faint("  webhooks did not load · ctrl+r retries")}
	case !m.Mounted:
		return slices.Concat(
			guideText(width, chrome.DefaultStyles.Bold, "Webhooks are off."),
			[]string{""},
			guideText(width, lipgloss.NewStyle(), "Open /extensions, select webhooks and press enter to turn it on for every session."),
			guideText(width, chrome.DefaultStyles.Faint, "Come back here to add a hook."),
		)
	}
	rows := slices.Concat(
		guideText(width, chrome.DefaultStyles.Bold, "Wake a session with a signed request"),
		guideText(width, chrome.DefaultStyles.Faint, "Each hook has its own URL and secret; a delivery it accepts wakes the session it belongs to."),
		[]string{""},
	)
	rows = append(rows, guideStep(width, "1", "Add a hook with ctrl+o", "Name it and pick the session it wakes. A generated secret is shown once, right after you add it.")...)
	rows = append(rows, guideStep(width, "2", "Copy its URL with ctrl+l", "The address is on 127.0.0.1; put a tunnel or proxy in front of it for a sender elsewhere.")...)
	rows = append(rows, guideStep(width, "3", "Sign every POST", "X-Albedo-Signature: sha256=<HMAC-SHA256 of the exact body, hex>, keyed with the secret.")...)
	return rows
}

// footer is the keys for what is open and one status: a failure, a notice,
// work in flight, or what the hooks are doing.
func (m WebhooksPageModel) footer(render chrome.FooterRenderer, width int) string {
	switch {
	case m.Reveal != nil:
		status, urgent := m.status()
		return render(width, []chrome.Hint{{Key: "ctrl+l", Does: "copy"}, {Key: "enter", Does: "done"}}, status, urgent)
	case m.Form != nil:
		return m.formFooter(render, width)
	case m.confirm.Asking():
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	return render(width, m.browseHints(), status, urgent)
}

// status is the footer's state beside the keys. An urgent status takes a row
// of its own when the keys do not leave room for it.
func (m WebhooksPageModel) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("saving…"), true
	case m.Loading:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	case !m.Mounted && len(m.Hooks) > 0:
		return chrome.DefaultStyles.Warning.Render("Webhooks are not listening · enable them in /extensions"), true
	}
	return "", false
}

// browseHints keeps the main hook action and session agent access visible
// first, then the hook's own actions.
func (m WebhooksPageModel) browseHints() []chrome.Hint {
	if !m.Loaded {
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	}
	_, selected := m.current()
	var hints []chrome.Hint
	if selected {
		hints = append(hints, chrome.Hint{Key: "enter", Does: "toggle"})
	}
	hints = append(hints, chrome.Hint{Key: "ctrl+t", Does: "agent access"}, chrome.Hint{Key: "ctrl+o", Does: "add hook"})
	if selected {
		hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit"}, chrome.Hint{Key: "ctrl+l", Does: "copy url"}, chrome.Hint{Key: "ctrl+d", Does: "delete"}, chrome.Hint{Key: "ctrl+g", Does: "new secret"})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

// formFooter is the form's keys, with a failure or the save in flight above them.
func (m WebhooksPageModel) formFooter(render chrome.FooterRenderer, width int) string {
	line := m.Form.footer(render, width)
	switch {
	case m.Error != "":
		var rows []string
		for _, l := range svWrap(m.Error, max(1, width-2), 2) {
			rows = append(rows, " "+chrome.DefaultStyles.Error.Render(l))
		}
		return strings.Join(append(rows, line), "\n")
	case m.Saving:
		return render(width, nil, chrome.DefaultStyles.Busy.Render("saving…"), true) + "\n" + line
	}
	return line
}

// formRows is the form in the list's place, scrolled to keep its focused field in view.
func (m WebhooksPageModel) formRows(width, height int, pick *terminalui.RowPick) []string {
	pick.Offset = -max(0, 1+m.Form.Focus-height+1)
	return inset(scrolled(m.Form.view(width-1, pick), 1+m.Form.Focus, height))
}

// revealRows is the generated secret, shown once, in the list's place. Its
// session and warning sit on rows of their own so a narrow terminal keeps them.
func (m WebhooksPageModel) revealRows(_, _ int) []string {
	r := m.Reveal
	return inset([]string{
		chrome.DefaultStyles.Bold.Render("signing secret for " + r.Hook),
		chrome.DefaultStyles.Faint.Render("→ " + sessionLabel(m.Sessions, r.Session, m.SessionID)),
		chrome.DefaultStyles.Warning.Render("shown only once; copy it now"),
		"",
		"  " + chrome.DefaultStyles.Prompt.Render(r.Secret),
	})
}

// intakeStopped stands in for a hook's URL once the daemon's webhook intake
// listener gave up; senders reach nothing until the daemon restarts.
const intakeStopped = "webhooks stopped listening · restart the daemon"

// entry is how a hook reads in the list: its state in front, its URL under
// its name, and the deliveries waiting for its session at the edge.
func (m WebhooksPageModel) entry(hook webhookEntry) listEntry {
	lead, tag := chrome.DefaultStyles.Faint.Render("off"), ""
	if hook.Enabled {
		lead = chrome.DefaultStyles.Success.Render("on")
	}
	if hook.Queued > 0 {
		tag = chrome.DefaultStyles.Warning.Render(fmt.Sprintf("%d queued", hook.Queued))
	}
	section := sessionLabel(m.Sessions, hook.Session, m.SessionID)
	return listEntry{
		key:     hook.ID,
		section: section,
		lead:    lead, leadAction: chrome.Hint{Key: "enter", Does: "toggle"},
		name:   hook.Name,
		desc:   cmp.Or(hook.URL, intakeStopped),
		tag:    tag,
		search: []string{section},
		detail: func(width int) []string { return m.details(hook, width) },
	}
}

// details is the pane: the url first, so a short stacked pane keeps it, then
// the session it wakes, how deliveries are signed, and what is waiting.
func (m WebhooksPageModel) details(hook webhookEntry, width int) []string {
	state := "off (404)"
	if hook.Enabled {
		state = "on"
	}
	lines := paneTitle(hook.Name, state, width)
	url := intakeStopped
	if address := cmp.Or(hook.Address, hook.URL); address != "" {
		url = "POST " + address
	}
	lines = append(lines, factRows("url", ansi.Truncate(url, max(1, width-factLabelW), "…"), width)...)
	lines = append(lines, factRows("wakes", sessionLabel(m.Sessions, hook.Session, m.SessionID), width)...)
	lines = append(lines, factRows("signature", hook.Header+": "+hook.Prefix+"<hex HMAC-SHA256 of the body>", width)...)
	lines = append(lines, factRows("secret", "stored · ctrl+g makes a new one", width)...)
	inbox := "empty"
	if hook.Queued > 0 {
		inbox = fmt.Sprintf("%d waiting for the session", hook.Queued)
		if hook.Deferred != "" {
			inbox += " · last attempt: " + hook.Deferred
		}
	}
	return append(lines, factRows("inbox", inbox, width)...)
}

// scrolled is the window of rows lines that keeps line at in view.
func scrolled(lines []string, at, rows int) []string {
	start := max(0, at-rows+1)
	return lines[start:min(len(lines), start+rows)]
}

func (m WebhooksPageModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
