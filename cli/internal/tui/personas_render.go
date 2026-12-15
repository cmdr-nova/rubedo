package tui

import (
	"cmp"
	"fmt"
	"strings"

	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chrome"
)

func personaScopeLabel(workspace string) string {
	return cmp.Or(sessionText(chrome.HomePath(workspace)), "global")
}

func personaEntry(p daemon.Persona) listEntry {
	name := sessionText(p.Name)
	return listEntry{
		key: personaKey(p), name: name, desc: sessionText(p.Description),
		section: personaScopeLabel(p.Workspace),
		tag:     chrome.DefaultStyles.Faint.Render(fmt.Sprintf("r%d", p.Revision)),
		search:  []string{p.ID, p.Workspace},
		detail: func(width int) []string {
			lines := []string{chrome.DefaultStyles.Bold.Render(name), "", "ID: " + sessionText(p.ID), "Scope: " + personaScopeLabel(p.Workspace), fmt.Sprintf("Revision: %d", p.Revision)}
			if p.Model != nil {
				lines = append(lines, "Model: "+sessionText(*p.Model))
			}
			if p.Effort != nil {
				lines = append(lines, "Reasoning: "+sessionText(*p.Effort))
			}
			lines = append(lines, "", plainText(p.Description), "", "Enter or Ctrl+E opens Markdown in $EDITOR.", "", "Saves change the catalog only. Source files and pinned sessions stay unchanged.")
			return strings.Split(ansi.Wrap(strings.Join(lines, "\n"), max(1, width), " "), "\n")
		},
	}
}

func (m *PersonasPageModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *PersonasPageModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	scope := personaScopeLabel(m.scope())
	frame := m.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/personas"), chrome.DefaultStyles.Faint.Render(scope), m.Keys(m.Width, render))
	if !m.Loaded {
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string {
			text := "Personas did not load. Ctrl+R retries."
			if m.Loading {
				text = "Loading personas…"
			}
			return scrollWindow(guideText(width, chrome.DefaultStyles.Faint, text), -1, width, height)
		}
	}
	if m.Draft != nil {
		frame.Meta = chrome.DefaultStyles.Faint.Render(personaScopeLabel(m.Draft.Definition.Workspace))
		frame.Title = chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/personas · "+sessionText(m.Draft.Definition.ID))
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string {
			lines := []string{chrome.DefaultStyles.Bold.Render("Unsaved catalog draft"), chrome.DefaultStyles.Faint.Render("Source files and pinned sessions stay unchanged."), ""}
			if m.Draft.Path != "" {
				lines = append(lines, chrome.DefaultStyles.Faint.Render("Recovery file: "+sessionText(m.Draft.Path)), "")
			}
			preview := m.Draft.Text
			if len(preview) > 16_384 {
				preview = preview[:16_384] + "\n… Preview shortened; use the editor for the full document."
			}
			for line := range strings.SplitSeq(strings.ToValidUTF8(preview, "\ufffd"), "\n") {
				lines = append(lines, sessionText(line))
			}
			// The shared frame owns clipping; leave long drafts to the external editor.
			return scrollWindow(inset(svWrap(strings.Join(lines, "\n"), max(1, width-2), height)), -1, width, height)
		}
	}
	return frame
}

func (m *PersonasPageModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, max(1, width), "")
	}
	var status string
	switch {
	case m.Saving:
		status = chrome.DefaultStyles.Busy.Render("Saving revision…")
	case m.Opening:
		status = chrome.DefaultStyles.Busy.Render("Opening editor…")
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(sessionText(m.Error))
	case m.Notice != "":
		status = chrome.DefaultStyles.Success.Render(m.Notice)
	case m.Loading:
		status = chrome.DefaultStyles.Faint.Render("Loading personas…")
	}
	var hints []chrome.Hint
	switch {
	case m.Saving || m.Opening:
	case m.Draft != nil:
		if m.Draft.Readable {
			hints = append(hints, chrome.Hint{Key: "enter", Does: "save revision"})
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit again"}, chrome.Hint{Key: "esc", Does: "discard"})
	default:
		if _, ok := m.current(); ok && !m.Loading {
			hints = append(hints, chrome.Hint{Key: "enter", Does: "edit"}, chrome.Hint{Key: "ctrl+e", Does: "edit"})
		}
		if m.Workspace != "" {
			hints = append(hints, chrome.Hint{Key: "ctrl+g", Does: "global/workspace"})
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
	}
	return render(max(1, width), hints, status, status != "")
}
