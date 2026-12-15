// Panel gallery and admission races that the real-daemon TUI test cannot time.
package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func init() {
	tuishots.Register("btw",
		tuishots.State{Name: "running", View: btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "running")
		})},
		tuishots.State{Name: "answered", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`. The caller sets the budget, and the transport only reports the outcome."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
		})},
		tuishots.State{Name: "answered-long-scrolled", View: btwShot(func(m *ChatModel) {
			answer := strings.Repeat("The retry budget is set by the caller before the transport runs.\n\nEach attempt reports its outcome, and the caller decides whether another attempt fits the budget.\n\n", 8)
			m.btw.exchange = btwExchange("how does the retry budget work?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.scroll = 6
		})},
		tuishots.State{Name: "failed", View: btwShot(func(m *ChatModel) {
			reason := "the provider returned an error"
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "failed")
			m.btw.exchange.Error = &reason
		})},
		tuishots.State{Name: "cancelled", View: btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "cancelled")
		})},
		tuishots.State{Name: "refusal", View: btwShot(func(m *ChatModel) {
			m.btw.notice = "This daemon is too old for side questions. Update the daemon, then ask again."
		})},
		tuishots.State{Name: "continue-in-flight", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.continuing = true
		})},
		tuishots.State{Name: "continue-failed", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.continueErr = "side_question_not_found: the source has no such exchange"
		})},
	)
}

func btwExchange(question, status string) *daemon.SideQuestion {
	return &daemon.SideQuestion{ID: "q1", Question: question, Status: status, AskedAt: 1794268800000}
}

func btwShot(setup func(*ChatModel)) func(width, height int) string {
	return func(width, height int) string {
		session := daemon.Session{ID: "a", Title: "retry budget", Workspace: shotHere, Model: "claude-opus-5-5", Provider: "claude"}
		m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
		defer m.Close()
		m.Status.Idle = true
		m.SetSize(width, height)
		m.btw.open = true
		setup(&m)
		m.refreshViewportContent()
		return m.View()
	}
}

func TestBtwEscClosesPanelWithoutInterruptingTurn(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.Status.Running = true
	m.btw.open = true
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Question: "why?", Status: "running", AskedAt: 1}
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.btw.open {
		t.Fatal("esc left the panel open")
	}
	if m.Stopping || !m.Status.Running {
		t.Fatalf("esc interrupted the turn: stopping=%v running=%v", m.Stopping, m.Status.Running)
	}
	if cmd == nil {
		t.Fatal("dismissing a running question sent no cancel")
	}
}

func TestBtwUnsupportedDaemonNeverBecomesPrompt(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	var cmds []tea.Cmd
	m.submitInput("/btw which file owns retries?", &cmds)
	if len(m.pendingUsers) != 0 {
		t.Fatalf("/btw became a prompt: %d pending", len(m.pendingUsers))
	}
	if !m.btw.open || !strings.Contains(m.btw.notice, "too old") {
		t.Fatalf("refusal notice state: open=%v notice=%q", m.btw.open, m.btw.notice)
	}
	if m.TextArea.Value() != "/btw which file owns retries?" {
		t.Fatalf("refusal lost the draft: %q", m.TextArea.Value())
	}
}

func TestBtwContinueHandleIsStablePerExchange(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	answer := "retry.go"
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Question: "which file?", Status: "answered", Answer: &answer, AskedAt: 1}
	if cmd := m.btwContinueCmd(); cmd == nil {
		t.Fatal("continue sent nothing for an answered exchange")
	}
	first := m.btw.continueHandle
	if first == nil {
		t.Fatal("continue kept no handle")
	}
	if cmd := m.btwContinueCmd(); cmd != nil {
		t.Fatal("continue started twice while in flight")
	}
	// A failed attempt retries under the same session ID.
	m.btw.continuing = false
	if cmd := m.btwContinueCmd(); cmd == nil {
		t.Fatal("retry sent nothing")
	}
	if m.btw.continueHandle != first {
		t.Fatal("retry changed the continuation session ID")
	}
}

func TestBtwStaleAskResultIsIgnored(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q-new"}
	m, _ = m.Update(ChatSideQuestionAskedMsg{QuestionID: "q-old", SessionID: "session", Generation: m.Generation, Result: daemon.SideQuestion{ID: "q-old", Question: "old?", Status: "running", AskedAt: 1}})
	if m.btw.exchange != nil || m.btw.pending == nil {
		t.Fatalf("stale ask result changed state: exchange=%v asking=%v", m.btw.exchange, m.btw.pending != nil)
	}
}

func TestBtwTerminalEventWinsOverAdmissionResponse(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.btw.open = true
	answer := "done"
	m.setSideQuestion(daemon.SideQuestion{ID: "q1", Question: "q", Status: "answered", Answer: &answer, AskedAt: 1})
	m, _ = m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.exchange.Status != "answered" {
		t.Fatalf("terminal status overwritten: %s", m.btw.exchange.Status)
	}
}

func TestBtwDismissedAdmissionStaysHiddenAndCancels(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.btw.open = true
	m.dismissBtw()
	m, cmd := m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.open || cmd == nil {
		t.Fatalf("dismiss lost: open=%v cancellation=%v", m.btw.open, cmd != nil)
	}
}

func TestBtwResetDiscardsPendingAdmission(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.resetSideQuestion(nil)
	m, _ = m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.exchange != nil || m.btw.pending != nil {
		t.Fatal("late admission restored exchange cleared by reset")
	}
}

func TestBtwPanelHeaderSanitizesDynamicText(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Status: "failed"}
	m.btw.continueErr = "\x1b[2Jcontinue\x07\nline two"

	head := m.btwPanelHeader(
		"\x1b]0;spoof\x07what\x08happened?\nnext line",
		"\x1b[45mboom\x1b[0m\x07\ndetail",
		60,
	)
	raw := strings.Join(head, "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07", "\x08"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("btwPanelHeader leaked control sequence %q in %q", bad, raw)
		}
	}
	plain := ansi.Strip(raw)
	for _, want := range []string{"what happened?", "next line", "boom", "detail", "continue", "line two"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("btwPanelHeader dropped %q:\n%s", want, plain)
		}
	}
}
