package chrome

import (
	"strings"
	"unicode"

	"albedo/cli/internal/terminalui/presentation"

	"github.com/charmbracelet/x/ansi"
)

func FirstLine(text string) string {
	for line := range strings.SplitSeq(text, "\n") {
		if line = strings.TrimSpace(line); line != "" {
			return line
		}
	}
	return ""
}

// SingleLine strips ANSI escapes, control characters, and direction overrides
// so dynamic text stays safely on one display row.
func SingleLine(text string) string {
	return presentation.SessionText(ansi.Strip(text))
}

// PlainLines returns text as rows of printable cells: untrusted text may carry
// ANSI escapes, tabs, direction overrides, and control characters that would
// corrupt surrounding UI.
func PlainLines(text string) []string {
	text = strings.NewReplacer("\r\n", "\n", "\r", "\n", "\t", "    ").Replace(ansi.Strip(text))
	return strings.Split(strings.Map(func(r rune) rune {
		if (unicode.IsControl(r) && r != '\n') || (r >= '\u202a' && r <= '\u202e') || (r >= '\u2066' && r <= '\u2069') {
			return ' '
		}
		return r
	}, text), "\n")
}

// PlainText sanitizes multiline text while preserving intentional line breaks.
func PlainText(text string) string { return strings.Join(PlainLines(text), "\n") }
