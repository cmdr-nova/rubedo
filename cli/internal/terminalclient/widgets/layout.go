// Package widgets provides shared terminal screen layout primitives.
package widgets

import (
	"strings"

	"charm.land/lipgloss/v2"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

func ScrollWindow(all []string, selectedAt, width, height int) []string {
	return DrawWindow(len(all), func(i int) string { return all[i] }, selectedAt, width, height)
}

// DrawWindow is ScrollWindow over n lines that line draws on demand, so a
// long list draws only the lines that show.
func DrawWindow(n int, line func(int) string, selectedAt, width, height int) []string {
	return DrawFrom(n, line, WindowStart(n, selectedAt, height), width, height)
}

// WindowStart is the first of n lines a window of height shows, centred on
// selectedAt.
func WindowStart(n, selectedAt, height int) int {
	if n <= height {
		return 0
	}
	return min(max(0, selectedAt-height/2), n-height)
}

// DrawFrom draws the window of n lines that starts at start.
func DrawFrom(n int, line func(int) string, start, width, height int) []string {
	cut := n > height && height >= 3
	out := make([]string, height)
	for i := range out {
		switch at := start + i; {
		case cut && (i == 0 && start > 0 || i == height-1 && at < n-1):
			out[i] = chrome.Fit(chrome.DefaultStyles.Faint.Render("   ···"), width)
		case at < n:
			out[i] = chrome.Fit(line(at), width)
		default:
			out[i] = strings.Repeat(" ", width)
		}
	}
	return out
}

func PaneBox(lines []string, inner, width, height int) []string {
	out := make([]string, 0, height)
	for _, l := range lines[:min(len(lines), height)] {
		out = append(out, " "+chrome.Fit(l, inner)+" ")
	}
	for len(out) < height {
		out = append(out, strings.Repeat(" ", width))
	}
	return out
}

func WrapText(text string, width, maxLines int) []string {
	lines := strings.Split(ansi.Wrap(text, width, " /"), "\n")
	if len(lines) > maxLines {
		lines = lines[:maxLines]
		last := strings.TrimRight(lines[maxLines-1], " ")
		lines[maxLines-1] = ansi.Truncate(last+" …", width, "…")
	}
	return lines
}

// Inset moves rows drawn in the list's place, a form or a guide, to the
// frame's one-cell edge.
func Inset(lines []string) []string {
	out := make([]string, len(lines))
	for i, l := range lines {
		out[i] = " " + l
	}
	return out
}

// DialogWidth is the box's width on a screen width columns wide: 60, or the
// screen less two under 64 columns.
func DialogWidth(width int) int {
	if width < 64 {
		return max(20, width-2)
	}
	return 60
}

// DialogFrame draws body in a rounded box outer columns wide, title in its top
// edge.
func DialogFrame(title string, body []string, outer int) []string {
	inner := outer - 2
	decor := chrome.DefaultStyles.Decor.Render
	head := "─ " + title + " "
	top := decor("╭─ ") + chrome.DefaultStyles.Bold.Render(title) + decor(" "+strings.Repeat("─", max(0, inner-ansi.StringWidth(head)))+"╮")
	rows := []string{top}
	for _, line := range body {
		line = ansi.Truncate(line, inner-4, "…")
		rows = append(rows, decor("│")+"  "+line+strings.Repeat(" ", max(0, inner-4-ansi.StringWidth(line)))+"  "+decor("│"))
	}
	return append(rows, decor("╰"+strings.Repeat("─", inner)+"╯"))
}

// Overlay lays box centred over the screen, which steps back to the faint
// ink under it.
func Overlay(screen string, box []string, width, height int) string {
	return terminalui.Dialog(screen, box, width, height, chrome.DefaultStyles.Decor)
}

// GuideText is a guide's paragraph wrapped to width in style, indented like
// list rows.
func GuideText(width int, style lipgloss.Style, text string) []string {
	var out []string
	for _, l := range WrapText(text, max(1, width-6), 4) {
		out = append(out, "  "+style.Render(l))
	}
	return out
}

// GuideStep is one numbered step of a guide: its title, then its detail
// faint and hung under the title.
func GuideStep(width int, n, title, detail string) []string {
	lines := []string{"  " + chrome.DefaultStyles.Prompt.Render(n) + "  " + title}
	for _, l := range WrapText(detail, max(1, width-9), 3) {
		lines = append(lines, "     "+chrome.DefaultStyles.Faint.Render(l))
	}
	return append(lines, "")
}

// ScrollFormRows is the window of rows lines that keeps line at in view.
func ScrollFormRows(lines []string, at, rows int) []string {
	start := max(0, at-rows+1)
	return lines[start:min(len(lines), start+rows)]
}
