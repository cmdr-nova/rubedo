package chrome

import (
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// FooterLine is the keys on the left and a status on the right. When both
// do not fit, an urgent status (an error, a notice, work in flight) takes
// a row of its own above the keys, and any other status gives way to them.
// The keys lose their labels only when no three labelled hints fit at all.
func FooterLine(width int, hints []Hint, status string, urgent bool) string {
	if len(hints) == 0 {
		return StatusRows(width, status)
	}
	if status != "" {
		left := FitHints(hints, width-ansi.StringWidth(status)-3)
		if left != "" && (urgent || left == " "+KeyHints(hints...)) {
			return left + strings.Repeat(" ", width-ansi.StringWidth(left)-ansi.StringWidth(status)-1) + status
		}
	}
	keys := FitHints(hints, width-1)
	if keys == "" {
		bare := make([]Hint, len(hints))
		for i, h := range hints {
			bare[i] = Hint{Key: h.Key}
			if h.Key == "" {
				bare[i].Does = h.Does
			}
		}
		keys = " " + ansi.Truncate(KeyHints(bare...), max(1, width-2), "…")
	}
	if urgent && status != "" {
		return StatusRows(width, status) + "\n" + keys
	}
	return keys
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
