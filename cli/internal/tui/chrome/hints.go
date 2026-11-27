package chrome

import (
	"github.com/charmbracelet/x/ansi"
	"slices"
	"strings"
)

type FooterRenderer func(int, []Hint, string, bool) string

func orderedHints(hints []Hint) []Hint {
	rank := func(h Hint) int {
		switch {
		case h.Key == "esc":
			return 4
		case h.Key == "ctrl+s" && (h.Does == "save" || h.Does == "allow"):
			return 0
		case h.Key == "enter":
			return 1
		case h.Key == "↑↓" || h.Key == "←→" || h.Key == "tab/↑↓":
			return 2
		default:
			return 3
		}
	}
	out := slices.Clone(hints)
	slices.SortStableFunc(out, func(a, b Hint) int { return rank(a) - rank(b) })
	return out
}

// KeyList renders every advertised action, in the same order as the footer.
func KeyList(_ int, hints []Hint, _ string, _ bool) string {
	lines := make([]string, 0, len(hints))
	for _, hint := range orderedHints(hints) {
		lines = append(lines, KeyHints(hint))
	}
	return strings.Join(lines, "\n")
}

func FitHints(hints []Hint, room int) string {
	if room <= 0 {
		return ""
	}
	ordered := orderedHints(hints)
	var exit []Hint
	if len(ordered) > 0 && ordered[len(ordered)-1].Key == "esc" {
		exit = ordered[len(ordered)-1:]
		ordered = ordered[:len(ordered)-1]
	}
	tail := exit
	if len(hints) > 2 {
		tail = append([]Hint{{Key: "F1", Does: "keys"}}, exit...)
	}
	for n := min(3, len(ordered)); n >= min(1, len(ordered)); n-- {
		list := append(slices.Clone(ordered[:n]), tail...)
		if len(list) == 0 {
			continue
		}
		if line := " " + KeyHints(list...); ansi.StringWidth(line) <= room {
			return line
		}
	}
	if len(ordered) > 0 && len(exit) > 0 {
		line := " " + KeyHints(ordered[0], exit[0])
		if ansi.StringWidth(line) <= room {
			return line
		}
	}
	if len(ordered) > 0 {
		return " " + ansi.Truncate(KeyHints(ordered[0]), max(0, room-1), "…")
	}
	return " " + ansi.Truncate(KeyHints(exit...), max(0, room-1), "…")
}
