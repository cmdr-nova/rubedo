package sessions

import (
	"fmt"
	"strings"
	"testing"

	"albedo/cli/internal/terminalclient/widgets"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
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
		idx := strings.Index(frame[y], "topic-")
		if idx < 0 {
			t.Fatalf("row %d lost topic- label", y)
		}
		label := frame[y][idx:][:8]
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
		if opened, ok := cmd().(widgets.PickerSelectMsg); !ok || opened.ID != item.ID {
			t.Fatalf("double-click did not open %s", item.ID)
		}
	})
}

// Clicking a painted chip focuses its own filter, including on compact pages
// and when the menu is already open on a different chip.
func TestSessionMouseInspectsPaintedFilter(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(48, 110).Draw(t, "width")
		height := rapid.IntRange(7, 36).Draw(t, "height")
		m := sessionsModel(width, height, nil)
		m.ensure()
		m.SearchInput.SetValue("needle")
		for _, field := range []string{"worktree", "pinned", "archived"} {
			token := "is:" + field
			if rapid.Bool().Draw(t, field) {
				token = "-" + token
			}
			m.typed, _, _ = m.typed.SetToken(token)
		}
		m.SyncChips()
		frame := strings.Split(ansi.Strip(m.View()), "\n")
		for _, chip := range m.Filter {
			found := false
			for y, line := range frame {
				x := strings.Index(line, chip.Token)
				if x < 0 {
					continue
				}
				click := tea.MouseClickMsg{Button: tea.MouseLeft, X: x + rapid.IntRange(0, len(chip.Token)-1).Draw(t, "token column"), Y: y}
				m, _ = m.Update(click)
				if !m.filterMenu || daemon.SessionFilterOptions()[m.suggestIdx].Token != chip.Token || m.SearchInput.Value() != "needle" || len(m.Filter) != 3 {
					t.Fatalf("click on %s did not inspect that filter", chip.Token)
				}
				m.FilterOverlay(m.View())
				found = true
				break
			}
			if !found {
				t.Fatalf("missing %s in rendered chips", chip.Token)
			}
		}
		m.filterMenu = false
		m.SetSize(rapid.IntRange(12, 17).Draw(t, "narrow width"), height)
		frame = strings.Split(ansi.Strip(m.View()), "\n")
		for y, line := range frame {
			if x := strings.Index(line, m.Filter[0].Token); x >= 0 {
				m, _ = m.Update(tea.MouseClickMsg{Button: tea.MouseLeft, X: x, Y: y})
				if m.filterMenu {
					t.Fatal("click entered a filter menu too small to display")
				}
			}
		}
	})
}
