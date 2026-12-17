package tui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
)

func TestClickWrappedComposer(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		m := newTestChatModel(t, &daemon.Session{ID: "draft"})
		m.SetSize(rapid.IntRange(46, 88).Draw(rt, "width"), rapid.IntRange(23, 44).Draw(rt, "height"))
		draft := strings.Repeat("across the page ", 7) + "界target"
		m.TextArea.SetValue(draft)
		m.syncLayout()
		for y, line := range strings.Split(ansi.Strip(m.View()), "\n") {
			before, _, ok := strings.Cut(line, "target")
			if !ok {
				continue
			}
			m.handleInput(tea.MouseClickMsg{X: ansi.StringWidth(before), Y: y, Button: tea.MouseLeft})
			m.TextArea.InsertString("!")
			if got := m.TextArea.Value(); got != strings.Replace(draft, "target", "!target", 1) {
				rt.Fatalf("draft after click: %q", got)
			}
			return
		}
		rt.Fatalf("wrapped target missing from composer")
	})
}
