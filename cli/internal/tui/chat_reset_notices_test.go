// The chat replaces its history on every stream reset, and a reset used to
// clear the notices with it. A session's first reset can land well after the
// chat opened (a loaded daemon took over 100 ms), so an editor that failed in
// the meantime lost its error before it was drawn. E2E meets that only when
// the daemon is slow; the rule is which resets keep a notice.
package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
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
