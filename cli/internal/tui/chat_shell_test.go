package tui

import (
	"errors"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"github.com/charmbracelet/x/ansi"
)

func TestCompactionStatusShowsStageCountAndElapsed(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	phase := daemon.PhaseCompacting
	m.Status.Running, m.Status.Phase = true, &phase
	total := int64(5)
	m.Status.Compaction = &protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "summarizing", Completed: 2, Total: &total, StartedAt: time.Now().Add(-4 * time.Second).Format(time.RFC3339)}
	got := m.statusLine()
	if !strings.HasPrefix(got, "compacting · coding-lcm · summarizing chunks 2/5 · ") || !strings.HasSuffix(got, "s") {
		t.Fatalf("status = %q", got)
	}
	m.Status.Compaction.Stage, m.Status.Compaction.Completed = "preparing", 0
	m.Status.Compaction.Total = nil
	if got := m.statusLine(); strings.Contains(got, "0 completed") || !strings.Contains(got, "preparing history") {
		t.Fatalf("preparing status = %q", got)
	}
	m.Status.Compaction.Stage, m.Status.Compaction.Completed, m.Status.Compaction.Total = "merging", 1, &total
	if got := m.statusLine(); !strings.Contains(got, "combining summaries 1/5") {
		t.Fatalf("merging status = %q", got)
	}
	active := int64(3)
	m.Status.Compaction.Total, m.Status.Compaction.Completed, m.Status.Compaction.Active = nil, 2, &active
	if got := m.statusLine(); !strings.Contains(got, "combining summaries 2 completed · 3 active") {
		t.Fatalf("merging active status = %q", got)
	}
	m.Status.Compaction.Total, m.Status.Compaction.Active = &total, nil
	m.Status.Compaction.Stage, m.Status.Compaction.Completed = "notes", 2
	if got := m.statusLine(); !strings.Contains(got, "rewriting notes 2/5") {
		t.Fatalf("notes status = %q", got)
	}
	m.Status.Compaction.Completed, m.Status.Compaction.Total = 0, nil
	for _, stage := range []string{"pre", "post"} {
		m.Status.Compaction.Stage = stage + "_compact_hook"
		m.Status.Compaction.Hook = nil
		if got := m.statusLine(); !strings.Contains(got, "running "+stage+"-compaction hooks") {
			t.Errorf("%s-compaction hook status = %q", stage, got)
		}
		m.Status.Compaction.Hook = new("keep-tasks")
		if got := m.statusLine(); !strings.Contains(got, "running "+stage+"-compaction hook keep-tasks") {
			t.Errorf("named %s-compaction hook status = %q", stage, got)
		}
	}
	m.Status.Compaction.Stage, m.Status.Compaction.Asking, m.Status.Compaction.Active = "pre_compact_hook", new(true), new(int64(1))
	if got := m.statusLine(); !strings.Contains(got, "pre-compaction hook keep-tasks: asking model") || strings.Contains(got, "1 active") {
		t.Errorf("asking status = %q", got)
	}
	m.Status.Compaction = nil
	if got := m.statusLine(); got != "compacting context" {
		t.Fatalf("legacy status = %q", got)
	}
}

func TestParseShellInputIsLiteralHumanPrefix(t *testing.T) {
	for _, tc := range []struct {
		input, command string
		ok             bool
	}{
		{"!echo \"foobar\"", "echo \"foobar\"", true},
		{"!  pwd  ", "pwd", true},
		{"echo !pwd", "", false},
		{"/run", "", false},
		{"/run is broken", "", false},
	} {
		got, ok := parseShellInput(tc.input)
		if got != tc.command || ok != tc.ok {
			t.Errorf("parseShellInput(%q) = %q,%v; want %q,%v", tc.input, got, ok, tc.command, tc.ok)
		}
	}
}

func TestFailedShellSubmissionRestoresDraftAndStableID(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "session", Workspace: "/work"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.shellIDsByCommand = map[string]string{"echo hi": "01a0fcea-2b00-7000-8000-000000000001"}
	m.shellSubmitting = true
	m.TextArea.Reset()
	m, _ = m.Update(ChatShellSubmitMsg{Err: errTestShell, SessionID: session.ID, Generation: m.Generation, OriginalInput: "!echo hi"})
	if m.TextArea.Value() != "!echo hi" {
		t.Fatalf("draft = %q", m.TextArea.Value())
	}
	if m.shellIDsByCommand["echo hi"] == "" {
		t.Fatal("uncertain retry ID was discarded")
	}
}

func TestShellEventDeduplicatesByCommandIDAndSanitizesOutput(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "session", Workspace: "/work"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	first := daemon.ShellCommand{ID: "shell-id", Command: "echo hi", Status: "running"}
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventShellCommand, ShellCommand: &first})
	second := first
	second.Status, second.Output = "completed", "safe\x1b]52;c;clipboard\a\n"
	second.OutputBytes = int64(len(second.Output))
	code := int64(0)
	second.ExitCode = &code
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventShellCommand, ShellCommand: &second})
	if m.History.Len() != 1 {
		t.Fatalf("history has %d shell rows", m.History.Len())
	}
	entry := m.History.Entries()[0]
	rows := strings.Join(m.Renderer.shellCard(entry, 80), "\n")
	if strings.Contains(rows, "\x1b]52") || strings.Contains(ansi.Strip(rows), "clipboard") {
		t.Fatalf("terminal control text survived rendering: %q", rows)
	}
}

// TestShellDeliveryReducerPreservesAckAndExecutionState catches out-of-order
// event/history/PUT snapshots that an E2E backend test cannot deterministically
// force through the terminal client's event reducer.
func TestShellDeliveryReducerPreservesAckAndExecutionState(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	pending := daemon.ShellCommand{ID: "shell-id", Command: "echo hi", Status: "completed", Delivery: "pending"}
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventShellCommand, ShellCommand: &pending})
	m.upsertShellCommand(daemon.ShellCommand{ID: pending.ID, Command: pending.Command, Status: "completed", Delivery: "delivered"})
	m.Follow = false
	m.SetSize(100, 24)
	if !strings.Contains(ansi.Strip(m.View()), "sent to agent") {
		t.Fatalf("ACK not visible in canonical chat view: %q", ansi.Strip(m.View()))
	}
	index := m.History.Find(pending.ID)
	entry := m.History.Entries()[index]
	rows := strings.Join(m.Renderer.shellCard(entry, 80), "\n")
	if !strings.Contains(ansi.Strip(rows), "sent to agent") {
		t.Fatalf("ACK not visible in shell card: %q", ansi.Strip(rows))
	}
	// An older history/PUT snapshot cannot undo an ACK or resurrect execution.
	m.upsertShellCommand(daemon.ShellCommand{ID: pending.ID, Command: pending.Command, Status: "running", Delivery: "pending", Output: "stale"})
	entry = m.History.Entries()[m.History.Find(pending.ID)]
	if entry.ShellCommand.Status != "completed" || entry.ShellCommand.Delivery != "delivered" {
		t.Fatalf("stale snapshot regressed shell state: %#v", entry.ShellCommand)
	}
	if strings.Contains(ansi.Strip(strings.Join(m.Renderer.shellCard(entry, 80), "\n")), "running · click to cancel") {
		t.Fatal("stale snapshot restored running/cancel state")
	}

	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset, Reset: daemon.ResetRecovery, ShellCommands: []daemon.ShellCommand{{ID: pending.ID, Command: pending.Command, Status: "completed", Delivery: "delivered"}}})
	entry = m.History.Entries()[m.History.Find(pending.ID)]
	if entry.ShellCommand.Delivery != "delivered" {
		t.Fatalf("reset lost delivery receipt: %#v", entry.ShellCommand)
	}
}

var errTestShell = errors.New("shell rejected")

func TestGrowingExpandedShellOutputIsRefreshed(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "session", Workspace: "/work"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	first := daemon.ShellCommand{ID: "shell-growing", Command: "yes", Status: "running", Output: "a", OutputBytes: 1}
	m.upsertShellCommand(first)
	entry := m.History.Entries()[0]
	entry.ShellOutputLoaded, entry.ShellExpandedOutput = true, "a"
	m.History.Replace(entry)
	first.Output, first.OutputBytes = "ab", 2
	m.upsertShellCommand(first)
	entry = m.History.Entries()[0]
	if entry.ShellOutputLoaded || entry.ShellExpandedOutput != "" {
		t.Fatalf("stale expansion retained: %#v", entry)
	}
}

func TestHumanComposerRoutesBangWithoutCreatingModelTurn(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "session", Workspace: "/work"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	var commands []tea.Cmd
	m.submitInput(`!echo "foobar"`, &commands)
	if !m.shellSubmitting || len(commands) != 1 || len(m.pendingUsers) != 0 {
		t.Fatalf("shell route state submitting=%v commands=%d model-turns=%d", m.shellSubmitting, len(commands), len(m.pendingUsers))
	}
}

// TestShellExpansionRejectsStaleReplies exercises request ordering that a daemon
// test cannot force through the TUI update loop.
func TestShellExpansionRejectsStaleReplies(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.SetSize(100, 24)
	a := daemon.ShellCommand{ID: "a", Command: "cat a", Status: "running", Output: "a", OutputBytes: 5}
	b := daemon.ShellCommand{ID: "b", Command: "cat b", Status: "completed", Output: "b", OutputBytes: 10}
	m.upsertShellCommand(a)
	open := func(id string) uint64 {
		entry := m.History.Entries()[m.History.Find(id)]
		if m.Renderer.Open == nil {
			m.Renderer.Open = map[string]bool{}
		}
		m.Renderer.Open[entryKey(entry)] = true
		if m.expandShellEntry(entry) == nil {
			t.Fatalf("no fetch for %s", id)
		}
		return m.shellOutputRequest
	}
	reply := func(id string, request uint64, text string, err error) tea.Cmd {
		return m.handleShellOutputMsg(ChatShellOutputMsg{ID: id, Request: request, Text: text, Err: err, SessionID: m.SessionID, Generation: m.Generation})
	}
	first := open("a")
	entry := m.History.Entries()[m.History.Find("a")]
	m.Renderer.Open[entryKey(entry)] = false
	m.collapseShellEntry(entry)
	if cmd := reply("a", first, "first", nil); cmd != nil {
		t.Fatal("closed expansion retried")
	}
	entry = m.History.Entries()[m.History.Find("a")]
	if entry.ShellOutputLoaded || entry.ShellExpandedOutput != "" {
		t.Fatal("closed expansion retained output")
	}
	second := open("a")
	if cmd := reply("a", first, "", errTestShell); cmd != nil || m.Notices.HasError() {
		t.Fatal("old error affected reopened expansion")
	}
	if !m.shellOutputLoading {
		t.Fatal("old reply cleared the current fetch")
	}
	m.upsertShellCommand(b)
	third := open("b")
	if cmd := reply("a", second, "x", nil); cmd != nil || m.Renderer.Open[entryKey(entry)] {
		t.Fatal("replaced expansion retried")
	}
	if cmd := reply("b", third, "0123456789", nil); cmd != nil {
		t.Fatal("complete expansion retried")
	}
	entry = m.History.Entries()[m.History.Find("b")]
	if !entry.ShellOutputLoaded || entry.ShellExpandedOutput != "0123456789" {
		t.Fatal("current expansion was not displayed")
	}
}

func TestShellExpansionRetriesWhenOutputGrows(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	command := daemon.ShellCommand{ID: "a", Status: "running", Output: "a", OutputBytes: 3}
	m.upsertShellCommand(command)
	entry := m.History.Entries()[0]
	m.Renderer.Open = map[string]bool{entryKey(entry): true}
	if m.expandShellEntry(entry) == nil {
		t.Fatal("no initial fetch")
	}
	request := m.shellOutputRequest
	command.OutputBytes = 4
	m.upsertShellCommand(command)
	if m.handleShellOutputMsg(ChatShellOutputMsg{ID: "a", Request: request, Text: "abc", SessionID: m.SessionID, Generation: m.Generation}) == nil {
		t.Fatal("growing output did not retry")
	}
	retry := m.shellOutputRequest
	if m.handleShellOutputMsg(ChatShellOutputMsg{ID: "a", Request: retry, Text: "abcd", SessionID: m.SessionID, Generation: m.Generation}) != nil {
		t.Fatal("complete output retried")
	}
	entry = m.History.Entries()[m.History.Find("a")]
	if !entry.ShellOutputLoaded || entry.ShellExpandedOutput != "abcd" {
		t.Fatal("retry did not display output")
	}
}
