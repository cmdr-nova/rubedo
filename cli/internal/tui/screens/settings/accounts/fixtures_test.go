package accounts

import (
	"testing"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// focusLoginRow puts the cursor on the row keyed id, so a test can read what
// that row says and offers.
func focusLoginRow(m *Model, id string) {
	m.ChoosePicker.FocusKey(id)
}

func pressCtrl(m Model, r rune) (Model, tea.Cmd) {
	return m.Update(tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl})
}

func (m *Model) View() string {
	return m.Overlay(m.Page().Render(m.Width, m.Height, chrome.PageChrome()))
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
