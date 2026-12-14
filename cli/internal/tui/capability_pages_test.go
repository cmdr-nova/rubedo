package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

const refusedReason = "MCP server 'docs' failed its connection check, so nothing was saved: the command docs-server is not on the daemon's PATH, and the server could not be started from the directory /srv/mcp/docs with the environment it was given"

func refusedSave(m CapabilityPageModel) CapabilityPageModel {
	m, _ = m.Update(capabilitySavedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 422, Code: protocol.ProblemMcpServerUnstartable, Message: refusedReason}})
	return m
}

// shownAboveKeys is whether the screen holds `text`, read across its wrapped
// rows, wholly above its last row, the keys.
func shownAboveKeys(view, text string) bool {
	rows := strings.Split(ansi.Strip(view), "\n")
	above := strings.Join(strings.Fields(strings.Join(rows[:len(rows)-1], " ")), " ")
	return strings.Contains(above, text)
}

// A refused save keeps the form open and shows its whole message above the
// keys, however narrow the screen: why the server did not connect ends it.
func TestARefusedMCPSaveShowsItsWholeReason(t *testing.T) {
	for _, width := range []int{50, 120} {
		m := refusedSave(capsModel("mcp", width, 30, capsServers(), true, nil, tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl}))
		if m.Form == nil || !shownAboveKeys(m.View(), refusedReason) {
			t.Fatalf("at %d columns the form closed or the reason was cut:\n%s", width, ansi.Strip(m.View()))
		}
	}
}

// On a terminal too short for the whole message, its end stays: that is
// where why is.
func TestARefusedMCPSaveKeepsItsEndOnAShortScreen(t *testing.T) {
	m := refusedSave(capsModel("mcp", 30, 9, capsServers(), true, nil, tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl}))
	if !shownAboveKeys(m.View(), "the environment it was given") {
		t.Fatalf("the reason's end was cut:\n%s", ansi.Strip(m.View()))
	}
}

// Turning a server on from the list with ctrl+g checks it too, and its
// refusal is read whole there as well.
func TestARefusedMCPEnableShowsItsWholeReason(t *testing.T) {
	m := capsModel("mcp", 80, 24, capsServers(), true, nil, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: 'g', Mod: tea.ModCtrl})
	if !m.Saving {
		t.Fatalf("ctrl+g did not save:\n%s", ansi.Strip(m.View()))
	}
	m = refusedSave(m)
	if !shownAboveKeys(m.View(), refusedReason) {
		t.Fatalf("the reason was cut:\n%s", ansi.Strip(m.View()))
	}
}

// The list keeps a filter above the page, and a ctrl+g refusal on a short
// terminal still keeps its end above the keys.
func TestARefusedMCPEnableKeepsItsEndOnAShortScreen(t *testing.T) {
	for _, height := range []int{9, 12, 14} {
		m := capsModel("mcp", 35, height, capsServers(), true, nil, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: 'g', Mod: tea.ModCtrl})
		m = refusedSave(m)
		if !shownAboveKeys(m.View(), "the environment it was given") {
			t.Fatalf("at %d rows the reason's end was cut:\n%s", height, ansi.Strip(m.View()))
		}
	}
}
