package chrome

import (
	"strings"
	"testing"

	"albedo/cli/internal/property"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"
)

// At every width the key under the pointer must be the one actually printed,
// even after aliases wrap and a short dialog scrolls past earlier actions.
func TestShortcutAtPaintedBinding(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(20, 110).Draw(t, "width")
		height := rapid.IntRange(11, 32).Draw(t, "height")
		cursor := rapid.IntRange(0, 4).Draw(t, "action")
		menu := NewShortcutMenu(ShortcutHints([]Hint{
			{Key: "enter", Does: "apply"}, {Key: "↑↓", Does: "select"},
			{Key: "tab/shift+tab", Does: "select", AliasFor: "↑↓"},
			{Key: "ctrl+n/p", Does: "select", AliasFor: "↑↓"},
			{Key: "ctrl+o", Does: "select"}, {Key: "esc", Does: "close"},
		}), cursor, rapid.IntRange(0, 10).Draw(t, "offset"), width, height)
		want := []string{"enter", "↑↓", "ctrl+o", "F1", "esc"}[cursor]
		if got := menu.PrimaryKey(); got != want {
			t.Fatalf("action %d dispatched %q, want %q", cursor, got, want)
		}
		frame := strings.Split(ansi.Strip(menu.Render("", width, height)), "\n")
		found := false
		for y, row := range frame {
			for _, key := range []string{"enter", "↑↓", "tab/shift+tab", "ctrl+n/p", "ctrl+o", "F1", "esc"} {
				before, _, ok := strings.Cut(row, key)
				if !ok || strings.Contains(row, "enter run") {
					continue
				}
				col := ansi.StringWidth(key) - 1
				got, at, close := menu.Hit(ansi.StringWidth(before)+col, y)
				if got != key || at != col || close {
					t.Fatalf("click on %q in %q returned %q at %d", key, row, got, at)
				}
				found = found || key == want
			}
		}
		if !found {
			t.Fatalf("selected binding %q missing from %q", want, frame)
		}
	})
}
