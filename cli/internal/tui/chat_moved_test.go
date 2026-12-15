package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func TestMovedRowsSanitizesHostWorkspaceAndDiagnostics(t *testing.T) {
	t.Run("moved with failed attach note", func(t *testing.T) {
		m := newTestChatModel(t, &daemon.Session{ID: "s1", Workspace: "/work"})
		m.moved = &daemon.SessionMoved{
			Host:      "\x1b]0;evil\x07remote\nhost",
			Workspace: "/repo\x1b[2J\x07/dir",
		}
		m.movedNote = "\x1b[45mssh failed\x07\ncheck host key"
		m.movedFailed = true

		rows := m.movedRows(80)
		raw := strings.Join(rows, "\n")
		for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07"} {
			if strings.Contains(raw, bad) {
				t.Fatalf("movedRows leaked control sequence %q in %q", bad, raw)
			}
		}
		plain := ansi.Strip(raw)
		for _, want := range []string{"moved to remote host", "/repo /dir", "ssh failed", "check host key"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("movedRows missing %q:\n%s", want, plain)
			}
		}
	})

	t.Run("moved with in-flight attach note", func(t *testing.T) {
		m := newTestChatModel(t, &daemon.Session{ID: "s1", Workspace: "/work"})
		m.moved = &daemon.SessionMoved{Host: "vassago"}
		m.movedNote = "\x1b[2Jopening\non vassago\x07"
		m.movedFailed = false

		rows := m.movedRows(80)
		raw := strings.Join(rows, "\n")
		for _, bad := range []string{"\x1b[2J", "\x07"} {
			if strings.Contains(raw, bad) {
				t.Fatalf("movedRows leaked control sequence %q in %q", bad, raw)
			}
		}
		plain := ansi.Strip(raw)
		if !strings.Contains(plain, "opening on vassago") {
			t.Fatalf("movedRows did not flatten single-line attach note:\n%s", plain)
		}
	})

	t.Run("move pending host", func(t *testing.T) {
		m := newTestChatModel(t, &daemon.Session{ID: "s1", Workspace: "/work"})
		m.movePending = &daemon.SessionMovePending{
			TransferID: "t1",
			Host:       "\x1b[45mvassago\x07\npeer",
		}

		rows := m.movedRows(80)
		raw := strings.Join(rows, "\n")
		for _, bad := range []string{"\x1b[45m", "\x07"} {
			if strings.Contains(raw, bad) {
				t.Fatalf("movedRows leaked control sequence %q in %q", bad, raw)
			}
		}
		plain := ansi.Strip(raw)
		if !strings.Contains(plain, "moving to vassago  peer · checklist pending") {
			t.Fatalf("movedRows unexpected pending host:\n%s", plain)
		}
	})
}
