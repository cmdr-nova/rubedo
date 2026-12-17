package terminal

import (
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/app"
	"albedo/cli/internal/platform/component"
	"albedo/cli/internal/tui"
)

// A wakeup carries no session data. Resolve it on the event loop so a slow
// command cannot publish an older session after a newer one.
type resumeWakeup struct{}

func wakeResume() tea.Msg { return resumeWakeup{} }

type resumeModel struct {
	tea.Model

	workspace *tui.Workspace
	token     string
	last      string
	pending   bool
}

func newResumeModel(root tea.Model, workspace *tui.Workspace, t *Service) *resumeModel {
	home, err := os.UserHomeDir()
	token := component.ResumeToken()
	if token == "" || !t.Capable || err != nil || filepath.Join(home, ".albedo") != t.Home {
		return nil
	}
	return &resumeModel{Model: root, workspace: workspace, token: token}
}

func (m *resumeModel) Init() tea.Cmd {
	m.pending = true
	return tea.Batch(m.Model.Init(), wakeResume)
}

func (m *resumeModel) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	next, cmd := m.Model.Update(msg)
	m.Model = next
	changed := m.workspace.LocalSessionID() != m.last
	switch msg.(type) {
	case tea.ResumeMsg, tui.ChatEditorFinishedMsg:
		changed = true
	}
	if changed && !m.pending {
		m.pending = true
		return m, tea.Batch(cmd, wakeResume)
	}
	return m, cmd
}

func (m *resumeModel) filter(_ tea.Model, msg tea.Msg) tea.Msg {
	if _, ok := msg.(resumeWakeup); !ok {
		return msg
	}
	m.pending = false
	m.last = m.workspace.LocalSessionID()
	return tea.RawMsg{Msg: resumeRecord(m.token, m.last, os.Getpid(), time.Now().Unix())}
}

// Bubble Tea emits ResumeMsg for its own suspend command. A shell can also
// stop and continue the process without going through that command.
func watchContinue(program *tea.Program) func() {
	continued := make(chan os.Signal, 1)
	done := make(chan struct{})
	signal.Notify(continued, syscall.SIGCONT)
	go func() {
		for {
			select {
			case <-continued:
				program.Send(resumeWakeup{})
			case <-done:
				return
			}
		}
	}()
	return func() {
		signal.Stop(continued)
		close(done)
	}
}

func resumeRecord(token, id string, pid int, seconds int64) string {
	record := "clear=1"
	if app.IsFullSessionID(id) {
		encode := base64.StdEncoding.EncodeToString
		record = "argv=" + encode([]byte("albedo")) + "," + encode([]byte("resume")) + "," + encode([]byte(id))
	}
	body := fmt.Sprintf("pid=%d:time=%d:%s", pid, seconds, record)
	digest := sha256.Sum256([]byte(body + ":" + token))
	return fmt.Sprintf("\x1b]7577;%s:mac=%x\x1b\\", body, digest)
}
