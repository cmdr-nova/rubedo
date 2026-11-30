// The chat replaces its history on every stream reset, and a reset used to
// clear the notices with it. A session's first reset can land well after the
// chat opened (a loaded daemon took over 100 ms), so an editor that failed in
// the meantime lost its error before it was drawn. E2E meets that only when
// the daemon is slow; the rule is which resets keep a notice.
package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func TestOnlyALaterResetClearsNotices(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s"})
	m.AddError("Could not finish editing the prompt: exit status 7")
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset, Reset: daemon.ResetInitial})
	if len(m.Notices) != 1 {
		t.Fatalf("the first reset dropped the notice: %v", m.Notices)
	}
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset, Reset: daemon.ResetRecovery})
	if len(m.Notices) != 0 {
		t.Fatalf("a recovery reset kept the notice: %v", m.Notices)
	}
}

func TestQueueBlockFollowsSessionStatus(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s"})
	m.SetSize(44, 20)
	initialHeight := m.Viewport.Height()
	const reason = "no enabled model provider extension handles this profile"
	blocked := daemon.AgentStatus{Idle: true, BlockingReason: reason}
	check := func(shown bool) {
		t.Helper()
		screen := strings.Join(strings.Fields(ansi.Strip(m.View())), " ")
		if got := strings.Contains(screen, reason); got != shown {
			t.Fatalf("block reason visible = %v, want %v: %q", got, shown, screen)
		}
		if height := m.Viewport.Height(); shown && height >= initialHeight || !shown && height != initialHeight {
			t.Fatalf("viewport height %d with block visible = %v (idle height %d)", height, shown, initialHeight)
		}
	}
	m.handleStreamEvent(daemon.StreamEvent{
		Type: daemon.EventReset, Reset: daemon.ResetInitial,
		Snapshot: &daemon.Session{Status: blocked},
	})
	check(true)
	m.handleStreamEvent(daemon.StreamEvent{Type: "status", Status: &daemon.AgentStatus{Idle: true}})
	check(false)
	m.handleStreamEvent(daemon.StreamEvent{Type: "status", Status: &blocked})
	check(true)
}
