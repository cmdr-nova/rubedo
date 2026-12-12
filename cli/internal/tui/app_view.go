package tui

import (
	"strings"

	"albedo/cli/internal/terminalclient"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chrome"
)

// markPrefix opens a private APC mark, which describes a row for selection and
// clicks rather than for the terminal. Ultraviolet preserves APC payloads, and
// Terminal.app prints unknown ones, so none may reach the screen.
const markPrefix = "\x1b_albedo:"

// stripPrivateMarks removes the marks from a frame. It scans for the prefix and
// copies only once it finds one. A mark's payload never contains an escape, so
// the first string terminator after it ends the mark, which is what the pattern
// `\x1b_albedo:[^\x1b]*\x1b\\` matched.
func stripPrivateMarks(s string) string {
	at := strings.Index(s, markPrefix)
	if at < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	last := 0
	for at >= 0 {
		payload := s[at+len(markPrefix):]
		end := strings.Index(payload, "\x1b\\")
		if end < 0 || strings.IndexByte(payload[:end], '\x1b') >= 0 {
			// not a mark after all: keep the text and look past this prefix
			b.WriteString(s[last : at+len(markPrefix)])
			last = at + len(markPrefix)
		} else {
			b.WriteString(s[last:at])
			last = at + len(markPrefix) + end + 2
		}
		next := strings.Index(s[last:], markPrefix)
		if next < 0 {
			break
		}
		at = last + next
	}
	b.WriteString(s[last:])
	return b.String()
}

// PointerModal prevents clicks on dimmed shortcut hints behind a dialog.
func (m *Workspace) PointerModal() bool {
	return (m.cd != nil && !m.cd.hidden) || (m.State == AppStateChat && (m.Chat.terms != nil || m.Chat.btw.open)) || (m.State == AppStateLogin && m.Login.terms != nil)
}

// DialogShortcut accepts only the active dialog's own action line.
func (m *Workspace) DialogShortcut(x, y int) (string, int) {
	box, hints := m.pointerDialog()
	return dialogShortcut(box, hints, m.Width, m.Height, x, y)
}

func (m *Workspace) DialogHints() []chrome.Hint {
	_, hints := m.pointerDialog()
	return hints
}

func (m *Workspace) pointerDialog() ([]string, []chrome.Hint) {
	var box []string
	var hints []chrome.Hint
	switch {
	case m.cd != nil && !m.cd.hidden:
		box = m.cd.view(m.Width, m.Height)
		hints = m.cd.mouseHints
	case m.State == AppStateChat && m.Chat.btw.open:
		box = m.Chat.btwPanelView(m.Width, m.Height)
		exchange := m.Chat.btw.exchange
		hints = m.Chat.btwPanelHints(exchange != nil && exchange.Status == "answered" && btwText(exchange.Answer) != "")
	default:
		b := m.Login.terms
		if m.State == AppStateChat {
			b = m.Chat.terms
		}
		if b == nil {
			return nil, nil
		}
		box, hints = b.view(m.Width, m.Height), b.hints()
	}
	return box, hints
}

func (m *Workspace) Route() terminalclient.Route { return m.State }
func (m *Workspace) Attached() *terminalclient.Client {
	if m.attachedTo == nil {
		return nil
	}
	return m.attachedTo.app.Client
}
func (m *Workspace) Size(width, height int) { m.Width, m.Height = width, height }
func (m *Workspace) WindowTitle() string    { return windowTitle(m.titleMode, m.ActiveSession) }
func (m *Workspace) Overlay(content string) string {
	if m.State != AppStateChat {
		content = stripPrivateMarks(content)
	}
	if m.State == AppStateLogin {
		content = m.Login.overlay(content)
	}
	if m.cd != nil && !m.cd.hidden {
		return overlay(content, m.cd.view(m.Width, m.Height), m.Width, m.Height)
	}
	return content
}

func (m *Workspace) personaPickerView(render chrome.FooterRenderer) string {
	if m.personaChanging {
		return chrome.DefaultStyles.Faint.Render("Changing persona…") + "\n" + m.personaPickerKeys(m.Width, render)
	}
	if m.personaLoading {
		return chrome.DefaultStyles.Faint.Render("Loading personas…") + "\n" + m.personaPickerKeys(m.Width, render)
	}
	return m.PersonaPicker.ViewWithFooter(m.personaPickerFooter(render))
}

func (m *Workspace) personaPickerKeys(width int, render chrome.FooterRenderer) string {
	if m.personaChanging {
		return render(width, []chrome.Hint{{Key: "ctrl+c", Does: "quit"}}, "", false)
	}
	if m.personaLoading {
		return render(width, []chrome.Hint{{Key: "esc", Does: "cancel"}}, "", false)
	}
	return m.PersonaPicker.Keys(width, m.personaPickerFooter(render))
}

func (m *Workspace) personaPickerFooter(render chrome.FooterRenderer) chrome.FooterRenderer {
	return func(width int, hints []chrome.Hint, status string, urgent bool) string {
		if m.personaForSession {
			defaults := "off"
			if m.personaDefaults {
				defaults = "on"
			}
			hints = append(hints, chrome.Hint{Key: "ctrl+o", Does: "apply persona model/effort defaults: " + defaults})
			status, urgent = chrome.DefaultStyles.Faint.Render("defaults: "+defaults), true
			if m.personaError != "" {
				status += " · " + chrome.DefaultStyles.Error.Render(m.personaError)
			}
		}
		return render(width, hints, status, urgent)
	}
}

func (m *Workspace) sessionsPageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	page := m.SessionPicker.PageWithFooter(render)
	for _, n := range m.Notices {
		style := chrome.DefaultStyles.Faint
		if n.Error {
			style = chrome.DefaultStyles.Error
		}
		page.Notices = append(page.Notices, style.Render(n.Message))
	}
	return page
}

// PaneActivity describes the visible session to a terminal workspace manager.
// A session attached over SSH cannot be resumed against the local daemon.
type PaneActivity struct{ State, SessionID string }

func (m *Workspace) PaneActivity() PaneActivity {
	id := m.LocalSessionID()
	for m.attachedTo != nil {
		m = m.attachedTo.app
	}
	activity := PaneActivity{State: "idle", SessionID: id}
	chat := &m.Chat
	switch {
	case m.State == AppStateLogin:
		activity.State = "blocked"
	case m.ActiveSession == nil:
	case chat.terms != nil || chat.localPrompt.Pending() || chat.hostAuth != nil:
		activity.State = "blocked"
	case chat.streamStopped || chat.connecting():
		activity.State = "unknown"
	case chat.Status.Running || chat.isSending || chat.pendingSendCount() > 0 || chat.backgroundJobCount() > 0:
		activity.State = "working"
	}
	return activity
}

// LocalSessionID names the durable conversation that a local resume command opens.
func (m *Workspace) LocalSessionID() string {
	if m.attachedTo != nil || m.ActiveSession == nil {
		return ""
	}
	return m.ActiveSession.ID
}
