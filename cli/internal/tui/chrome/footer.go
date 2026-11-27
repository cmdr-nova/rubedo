package chrome

import (
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// FooterLine is the keys on the left and a status on the right. When both
// do not fit, an urgent status (an error, a notice, work in flight) takes
// a row of its own above the keys, and any other status gives way to them.
// Narrow footers drop secondary actions before the exit hint.
func FooterLine(width int, hints []Hint, status string, urgent bool) string {
	line, _ := footerLine(width, hints, status, urgent)
	return line
}

// FooterHintAt checks only the key labels that fit, excluding the status text.
func FooterHintAt(width int, hints []Hint, status string, urgent bool, hint Hint, x int) bool {
	_, keys := footerLine(width, hints, status, urgent)
	plain, label := ansi.Strip(keys), ansi.Strip(KeyHints(hint))
	prefix, _, visible := strings.Cut(plain, label)
	if !visible {
		return false
	}
	start := ansi.StringWidth(prefix)
	return x >= start && x < start+ansi.StringWidth(label)
}

// Return the visible shortcuts separately so the status can never claim a click.
func footerLine(width int, hints []Hint, status string, urgent bool) (string, string) {
	if len(hints) == 0 {
		return StatusRows(width, status), ""
	}
	if status != "" {
		left := FitHints(hints, width-ansi.StringWidth(status)-3)
		if left != "" && (urgent || left == FitHints(hints, width-1)) && ansi.StringWidth(left) <= width-ansi.StringWidth(status)-3 {
			return left + strings.Repeat(" ", width-ansi.StringWidth(left)-ansi.StringWidth(status)-1) + status, left
		}
	}
	keys := FitHints(hints, width-1)
	if urgent && status != "" {
		return StatusRows(width, status) + "\n" + keys, keys
	}
	return keys, keys
}

// StatusRows is a status on rows of its own, wrapped to two at most.
func StatusRows(width int, status string) string {
	rows := strings.Split(lipgloss.Wrap(status, max(1, width-2), " /"), "\n")
	if len(rows) > 2 {
		rows = rows[:2]
		rows[1] = ansi.Truncate(rows[1], max(1, width-3), "") + "…"
	}
	return " " + strings.Join(rows, "\n ")
}
