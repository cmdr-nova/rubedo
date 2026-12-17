package personas

import (
	"cmp"
	"fmt"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"
)

func personaScopeLabel(workspace string) string {
	return cmp.Or(chrome.SingleLine(chrome.HomePath(workspace)), "global")
}

func personaEntry(p daemon.Persona) widgets.ListRow {
	name := chrome.SingleLine(p.Name)
	return widgets.ListRow{
		Key: personaKey(p), Name: name, Desc: chrome.SingleLine(p.Description),
		Section: personaScopeLabel(p.Workspace),
		Tag:     chrome.DefaultStyles.Faint.Render(fmt.Sprintf("r%d", p.Revision)),
		Search:  []string{p.ID, p.Workspace},
		Detail: func(width int) []string {
			lines := []string{chrome.DefaultStyles.Bold.Render(name), "", "ID: " + chrome.SingleLine(p.ID), "Scope: " + personaScopeLabel(p.Workspace), fmt.Sprintf("Revision: %d", p.Revision)}
			if p.Model != nil {
				lines = append(lines, "Model: "+chrome.SingleLine(*p.Model))
			}
			if p.Effort != nil {
				lines = append(lines, "Reasoning: "+chrome.SingleLine(*p.Effort))
			}
			lines = append(lines, "", chrome.PlainText(p.Description), "", "Enter or Ctrl+E opens Markdown in $EDITOR.", "", "Saves change the catalog only. Source files and pinned sessions stay unchanged.")
			return strings.Split(ansi.Wrap(strings.Join(lines, "\n"), max(1, width), " "), "\n")
		},
	}
}

func (m *PageModel) page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *PageModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	scope := personaScopeLabel(m.scope())
	frame := m.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/personas"), chrome.DefaultStyles.Faint.Render(scope), m.Keys(m.Width, render), "No personas in this scope. Create one in web Settings or import a Markdown file with albedo personas import.")
	if !m.loaded {
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string {
			text := "Personas did not load. Ctrl+R retries."
			if m.Loading {
				text = "Loading personas…"
			}
			return widgets.ScrollWindow(guideText(width, chrome.DefaultStyles.Faint, text), -1, width, height)
		}
	}
	if m.draft != nil {
		frame.Meta = chrome.DefaultStyles.Faint.Render(personaScopeLabel(m.draft.Definition.Workspace))
		frame.Title = chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/personas · "+chrome.SingleLine(m.draft.Definition.ID))
		frame.Filter, frame.Detail = "", nil
		frame.List = func(width, height int) []string {
			lines := []string{chrome.DefaultStyles.Bold.Render("Unsaved catalog draft"), chrome.DefaultStyles.Faint.Render("Source files and pinned sessions stay unchanged."), ""}
			if m.draft.Path != "" {
				lines = append(lines, chrome.DefaultStyles.Faint.Render("Recovery file: "+chrome.SingleLine(m.draft.Path)), "")
			}
			preview := m.draft.Text
			if len(preview) > 16_384 {
				preview = preview[:16_384] + "\n… Preview shortened; use the editor for the full document."
			}
			for line := range strings.SplitSeq(strings.ToValidUTF8(preview, "\ufffd"), "\n") {
				lines = append(lines, chrome.SingleLine(line))
			}
			// The shared frame owns clipping; leave long drafts to the external editor.
			return widgets.ScrollWindow(inset(widgets.WrapText(strings.Join(lines, "\n"), max(1, width-2), height)), -1, width, height)
		}
	}
	return frame
}

func (m *PageModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, max(1, width), "")
	}
	var status string
	switch {
	case m.Saving:
		status = chrome.DefaultStyles.Busy.Render("Saving revision…")
	case m.opening:
		status = chrome.DefaultStyles.Busy.Render("Opening editor…")
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(chrome.SingleLine(m.Error))
	case m.Notice != "":
		status = chrome.DefaultStyles.Success.Render(m.Notice)
	case m.Loading:
		status = chrome.DefaultStyles.Faint.Render("Loading personas…")
	}
	var hints []chrome.Hint
	switch {
	case m.Saving || m.opening:
	case m.draft != nil:
		if m.draft.Readable {
			hints = append(hints, chrome.Hint{Key: "enter", Does: "save revision"})
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit again"}, chrome.Hint{Key: "esc", Does: "discard"})
	default:
		if _, ok := m.current(); ok && !m.Loading {
			hints = append(hints, chrome.Hint{Key: "enter", Does: "edit"}, chrome.Hint{Key: "ctrl+e", Does: "edit"})
		}
		if m.workspace != "" {
			hints = append(hints, chrome.Hint{Key: "ctrl+g", Does: "global/workspace"})
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
	}
	return render(max(1, width), hints, status, status != "")
}

func inset(lines []string) []string {
	out := make([]string, len(lines))
	for i, l := range lines {
		out[i] = " " + l
	}
	return out
}

func guideText(width int, style lipgloss.Style, text string) []string {
	var out []string
	for _, l := range widgets.WrapText(text, max(1, width-6), 4) {
		out = append(out, "  "+style.Render(l))
	}
	return out
}
