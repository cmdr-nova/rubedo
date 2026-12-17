package widgets

import (
	"slices"
	"strings"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// MarkedCell highlights matching bytes in a width-limited terminal cell.
func MarkedCell(s string, hits []int, width int, base lipgloss.Style) string {
	if width <= 0 {
		return ""
	}
	plain := ansi.Truncate(s, width, "…")
	kept := len(plain)
	if plain != s {
		kept -= len("…")
	}
	hit := chrome.DefaultStyles.Prompt.Inherit(base)
	var b strings.Builder
	start, marked := 0, false
	flush := func(end int) {
		if end > start {
			style := base
			if marked {
				style = hit
			}
			b.WriteString(style.Render(plain[start:end]))
		}
	}
	for i := range plain {
		if m := i < kept && slices.Contains(hits, i); m != marked {
			flush(i)
			start, marked = i, m
		}
	}
	flush(len(plain))
	return b.String() + strings.Repeat(" ", max(0, width-ansi.StringWidth(plain)))
}
