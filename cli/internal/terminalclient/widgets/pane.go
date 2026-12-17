package widgets

import (
	"math"
	"strings"

	"albedo/cli/internal/terminalclient/chrome"
)

// DetailPane draws detail lines as a pane at exactly width × height.
func DetailPane(detail func(width int) []string) func(width, height int) []string {
	return func(width, height int) []string {
		inner := max(1, width-2)
		return PaneBox(detail(inner), inner, width, height)
	}
}

// PaneTitle opens a detail pane: the name in bold, a description under it,
// and a rule.
func PaneTitle(name, description string, width int) []string {
	var lines []string
	for _, l := range WrapText(name, width, 2) {
		lines = append(lines, chrome.DefaultStyles.Bold.Render(l))
	}
	for _, l := range WrapText(description, width, 3) {
		if l != "" {
			lines = append(lines, chrome.DefaultStyles.Muted.Render(l))
		}
	}
	return append(lines, chrome.DefaultStyles.Decor.Render(strings.Repeat("─", width)))
}

// FactLabelWidth is the label column of a detail pane's facts.
const FactLabelWidth = 13

// FactRows is one labelled fact of a detail pane; a long value wraps under
// itself, and past four rows it ends in an ellipsis.
func FactRows(label, value string, width int) []string {
	return factRowsUpTo(label, value, width, 4)
}

// WholeFactRows is FactRows that never cuts the value: for a path or a reason
// the user must read to act on.
func WholeFactRows(label, value string, width int) []string {
	return factRowsUpTo(label, value, width, math.MaxInt)
}

func factRowsUpTo(label, value string, width, maxLines int) []string {
	var lines []string
	for i, l := range WrapText(value, max(1, width-FactLabelWidth), maxLines) {
		cell := strings.Repeat(" ", FactLabelWidth)
		if i == 0 {
			cell = chrome.DefaultStyles.Muted.Render(chrome.Cell(label, FactLabelWidth, false))
		}
		lines = append(lines, cell+l)
	}
	return lines
}

// PaneNote is faint explanatory text at the foot of a detail pane.
func PaneNote(text string, width int) []string {
	var lines []string
	for _, l := range WrapText(text, width, 6) {
		lines = append(lines, chrome.DefaultStyles.Faint.Render(l))
	}
	return lines
}
