// The /btw side question panel in every state a person sees, for the shot
// gallery, plus the key routing an E2E run cannot force deterministically.
package tui

import (
	"io"
	"net/http"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func init() {
	registerShots("btw",
		shotState{"running", btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "running")
		})},
		shotState{"answered", btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`. The caller sets the budget, and the transport only reports the outcome."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
		})},
		shotState{"answered-long-scrolled", btwShot(func(m *ChatModel) {
			answer := strings.Repeat("The retry budget is set by the caller before the transport runs.\n\nEach attempt reports its outcome, and the caller decides whether another attempt fits the budget.\n\n", 8)
			m.btw.exchange = btwExchange("how does the retry budget work?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.scroll = 6
		})},
		shotState{"failed", btwShot(func(m *ChatModel) {
			reason := "the provider returned an error"
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "failed")
			m.btw.exchange.Error = &reason
		})},
		shotState{"cancelled", btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "cancelled")
		})},
		shotState{"refusal", btwShot(func(m *ChatModel) {
			m.btw.notice = "This daemon is too old for side questions. Update the daemon, then ask again."
		})},
		shotState{"continue-in-flight", btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.continuing = true
		})},
		shotState{"continue-failed", btwShot(func(m *ChatModel) {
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

func TestBtwReopenAndResetClearExchange(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	var cmds []tea.Cmd
	m.submitInput("/btw", &cmds)
	if !m.btw.open || m.btw.exchange != nil {
		t.Fatalf("/btw with no exchange: open=%v exchange=%v", m.btw.open, m.btw.exchange)
	}
	answer := "retry.go"
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventSideQuestion, SideQuestion: &daemon.SideQuestion{ID: "q1", Question: "which file?", Status: "answered", Answer: &answer, AskedAt: 1}})
	if m.btw.exchange == nil || m.btw.exchange.Status != "answered" {
		t.Fatalf("stream event did not set the exchange: %#v", m.btw.exchange)
	}
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset, Reason: "recovery"})
	if m.btw.exchange != nil {
		t.Fatalf("reset to null kept the exchange: %#v", m.btw.exchange)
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

func TestBtwAskShowsAnswerAndEscDoesNotInterrupt(t *testing.T) {
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut && strings.Contains(r.URL.Path, "/side-questions/") {
			body, _ := io.ReadAll(r.Body)
			if !strings.Contains(string(body), "which file") {
				t.Errorf("ask body = %s", body)
			}
			id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
			_, _ = io.WriteString(w, `{"side_question":{"id":"`+id+`","question":"which file owns retries?","status":"running","answer":null,"error":null,"asked_at":1,"continuation_session_id":null}}`)
			return
		}
		w.WriteHeader(http.StatusNotFound)
	})
	session := &daemon.Session{ID: "session", Workspace: "/work"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	t.Cleanup(m.Close)
	m.Status.Running = true
	var cmds []tea.Cmd
	m.TextArea.SetValue("/btw which file owns retries?")
	m.submitInput("/btw which file owns retries?", &cmds)
	if len(m.pendingUsers) != 0 || len(cmds) != 1 {
		t.Fatalf("ask state pending=%d cmds=%d", len(m.pendingUsers), len(cmds))
	}
	asked, ok := cmds[0]().(ChatSideQuestionAskedMsg)
	if !ok || asked.Err != nil {
		t.Fatalf("ask result = %#v", asked)
	}
	m, _ = m.Update(asked)
	if m.btw.exchange == nil || m.btw.exchange.Status != "running" || !m.btw.open {
		t.Fatalf("panel after ask: %#v open=%v", m.btw.exchange, m.btw.open)
	}
	answer := "retry.go"
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventSideQuestion, SideQuestion: &daemon.SideQuestion{ID: asked.QuestionID, Question: "which file owns retries?", Status: "answered", Answer: &answer, AskedAt: 1}})
	if view := ansi.Strip(m.View()); !strings.Contains(view, "retry.go") {
		t.Fatalf("answer not in panel:\n%s", view)
	}
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.btw.open || m.Stopping || !m.Status.Running {
		t.Fatalf("esc state open=%v stopping=%v running=%v", m.btw.open, m.Stopping, m.Status.Running)
	}
	// /btw alone reopens the same exchange.
	m.submitInput("/btw", &cmds)
	if !m.btw.open || m.btw.exchange == nil || m.btw.exchange.Status != "answered" {
		t.Fatalf("reopen state open=%v exchange=%#v", m.btw.open, m.btw.exchange)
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
