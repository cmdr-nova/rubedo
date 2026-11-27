package tui

import (
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// Side by side needs this much terminal; a narrower one with this many body
// rows stacks the pane under the list instead, which gets the larger part.
const (
	paneMinWidth  = terminalui.SideWidth
	paneMinHeight = terminalui.SideHeight
)

// inset moves rows drawn in the list's place, a form or a guide, to the
// frame's one-cell edge.
func inset(lines []string) []string {
	out := make([]string, len(lines))
	for i, l := range lines {
		out[i] = " " + l
	}
	return out
}

// guideText is a guide's paragraph wrapped to width in style, indented like
// list rows.
func guideText(width int, style lipgloss.Style, text string) []string {
	var out []string
	for _, l := range svWrap(text, max(1, width-6), 4) {
		out = append(out, "  "+style.Render(l))
	}
	return out
}

// guideStep is one numbered step of a guide: its title, then its detail
// faint and hung under the title.
func guideStep(width int, n, title, detail string) []string {
	lines := []string{"  " + chrome.DefaultStyles.Prompt.Render(n) + "  " + title}
	for _, l := range svWrap(detail, max(1, width-9), 3) {
		lines = append(lines, "     "+chrome.DefaultStyles.Faint.Render(l))
	}
	return append(lines, "")
}

// halfPane is half the terminal, for previews that read like text.
func halfPane(width int) int { return width - width/2 - ansi.StringWidth(svSep()) }

func pageTheme() terminalui.Chrome {
	return terminalui.Chrome{Shortcuts: chrome.Shortcuts, Title: chrome.TitleRule, Rule: chrome.DefaultStyles.Decor, Divider: svSep()}
}

// notice is a notice in the colour of what it reports: a warning, or a save
// that went through.
func notice(text string, warns bool) string {
	if warns {
		return chrome.DefaultStyles.Warning.Render(text)
	}
	return chrome.DefaultStyles.Success.Render(text)
}
