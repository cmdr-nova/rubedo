package agents

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// The "you" node belongs to the drawing even though keyboard cycling skips it.
func TestClickPaintedGraphNode(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := agentsShotModel(rapid.IntRange(45, 140).Draw(t, "width"), rapid.IntRange(26, 48).Draw(t, "height"))
		for _, name := range []string{"you", "lead"} {
			found := false
			for y, line := range strings.Split(ansi.Strip(m.View()), "\n") {
				left, _, _ := strings.Cut(line, "│")
				pos := strings.Index(left, " "+name)
				if pos < 0 || !strings.ContainsAny(left[:pos], "◆●◉○") {
					continue
				}
				col := ansi.StringWidth(left[:pos]) + 1
				m, _ = m.Update(tea.MouseClickMsg{Button: tea.MouseLeft, X: col, Y: y})
				if m.selected != name {
					t.Fatalf("click on %s selected %s", name, m.selected)
				}
				found = true
				break
			}
			if !found {
				t.Fatalf("%s missing from graph", name)
			}
		}
	})
}
