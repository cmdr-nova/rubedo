package chrome

import (
	"albedo/cli/internal/terminalui"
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
	keyWidth := len("F1")
	for _, hint := range hints {
		keyWidth = max(keyWidth, ansi.StringWidth(hint.Key))
	}
	for _, hint := range ShortcutHints(hints) {
		if hint.Key != "" {
			hint.Key += strings.Repeat(" ", keyWidth-ansi.StringWidth(hint.Key)+1)
		}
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
		tail = append([]Hint{{Key: "F1", Does: "help"}}, exit...)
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

// Shortcuts displays the active screen's full shortcut list over its content.
func Shortcuts(base string, rows []string, offset *int, width, height int) string {
	inner, room := shortcutSize(width, height, len(rows))
	*offset = min(max(0, *offset), max(0, len(rows)-room))
	start := *offset

	lines := []string{DefaultStyles.Bold.Render("Shortcuts"), ""}
	for _, row := range rows[start:min(len(rows), start+room)] {
		line := ansi.Truncate(row, inner, "…")
		lines = append(lines, line)
	}
	lines = append(lines, "", DefaultStyles.Muted.Render(ansi.Truncate("↑↓ scroll   esc close", inner, "…")))
	box := PopoverStyle().Width(inner+4).Padding(0, 1).Render(strings.Join(lines, "\n"))
	return terminalui.Dialog(base, strings.Split(box, "\n"), width, height, DefaultStyles.Decor)
}

// ShortcutHints returns actions in the order painted by KeyList.
func ShortcutHints(hints []Hint) []Hint {
	return orderedHints(append(slices.Clone(hints), Hint{"F1", "help"}))
}

func shortcutSize(width, height, count int) (int, int) {
	return max(1, min(44, width-6)), min(count, max(1, height-7))
}

// ShortcutAt translates a click inside the centered shortcuts dialog.
func ShortcutAt(count, offset, width, height, x, y int) (index, col int, close bool) {
	inner, visible := shortcutSize(width, height, count)
	left := max(0, (width-inner-4)/2) + 2
	top := max(0, (height-min(height, visible+6))/2) + 3
	if x < left || x >= min(width, left+inner) {
		return -1, 0, false
	}
	row := y - top
	if row == visible+1 {
		return -1, 0, true
	}
	if row < 0 || row >= visible {
		return -1, 0, false
	}
	return row + min(offset, max(0, count-visible)), x - left, false
}
