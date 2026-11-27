package tui

import (
	"fmt"
	"strings"
	"testing"

	"albedo/cli/internal/property"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"
)

// A real double-click lands twice on the same terminal cell, even when
// changing the selection would normally recenter a long list.
func TestSessionMouseOpensPaintedRow(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(55, 130).Draw(t, "width")
		height := rapid.IntRange(18, 40).Draw(t, "height")
		m := sessionsModel(width, height, nil)
		sessions := manySessions(m.clock(), 60, false)
		for i := range sessions {
			sessions[i].Title = fmt.Sprintf("topic-%02d", i)
		}
		m.SetSessions(sessions, nil)
		m.focus("s30")
		frame := strings.Split(ansi.Strip(m.View()), "\n")
		var ys []int
		for y, line := range frame {
			if strings.HasPrefix(line, "──") {
				break
			} // The narrow preview starts below the divider.
			if strings.Contains(line, "topic-") && strings.Index(line, "topic-") < 12 {
				ys = append(ys, y)
			}
		}
		if len(ys) == 0 {
			t.Fatal("no clickable sessions in list")
		}
		y := rapid.SampledFrom(ys).Draw(t, "display row")
		label := frame[y][strings.Index(frame[y], "topic-"):][:8]
		click := tea.MouseClickMsg{Button: tea.MouseLeft, X: 5, Y: y}
		m, _ = m.Update(click)
		item, _ := m.Highlighted()
		if item.ID != "s"+label[6:] {
			t.Fatalf("clicked %s, selected %s", label, item.ID)
		}
		m.View()
		_, cmd := m.Update(click)
		if cmd == nil {
			t.Fatal("second click lost its target")
		}
		if opened, ok := cmd().(PickerSelectMsg); !ok || opened.ID != item.ID {
			t.Fatalf("double-click did not open %s", item.ID)
		}
	})
}
