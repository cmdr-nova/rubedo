package chrome

import (
	"strings"

	"github.com/charmbracelet/x/ansi"
)

// Cell fits plain text into exactly w columns.
func Cell(s string, w int, right bool) string {
	if w <= 0 {
		return ""
	}
	s = ansi.Truncate(s, w, "…")
	pad := strings.Repeat(" ", max(0, w-ansi.StringWidth(s)))
	if right {
		return pad + s
	}
	return s + pad
}

// Fit pads or cuts a styled line to exactly w columns.
func Fit(s string, w int) string { return Cell(s, w, false) }
