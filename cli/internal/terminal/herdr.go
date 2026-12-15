package terminal

import (
	"context"
	"os"
	"os/exec"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/tui"
)

// herdrModel observes the same workspace the event loop just updated.
// Only the worker invokes Herdr, keeping pane I/O off the input path.
type herdrModel struct {
	tea.Model

	workspace *tui.Workspace
	changes   chan tui.PaneActivity
	done      chan struct{}
	last      tui.PaneActivity
}

func herdrPane(ctx context.Context, workspace *tui.Workspace) *herdrModel {
	pane := os.Getenv("HERDR_PANE_ID")
	if pane == "" {
		return nil
	}
	binary, err := exec.LookPath("herdr")
	if err != nil {
		return nil
	}
	m := &herdrModel{Model: workspace.Client, workspace: workspace, changes: make(chan tui.PaneActivity, 1), done: make(chan struct{})}
	go m.report(ctx, binary, pane)
	m.publish()
	return m
}

func (m *herdrModel) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	model, cmd := m.Model.Update(msg)
	m.Model = model
	m.publish()
	return m, cmd
}

func (m *herdrModel) publish() {
	activity := m.workspace.PaneActivity()
	if m.last == activity {
		return
	}
	m.last = activity
	select {
	case <-m.changes:
	default:
	}
	m.changes <- activity
}

func (m *herdrModel) report(ctx context.Context, binary, pane string) {
	defer close(m.done)
	baseCtx := context.WithoutCancel(ctx)
	run := func(args ...string) error {
		runCtx, cancel := context.WithTimeout(baseCtx, time.Second)
		defer cancel()
		return exec.CommandContext(runCtx, binary, args...).Run() //nolint:gosec // G204: binary is the configured herdr executable path
	}
	for activity := range m.changes {
		args := []string{"pane", "report-agent", pane, "--source", "custom:albedo", "--agent", "albedo", "--state", activity.State}
		if activity.SessionID != "" {
			full := append(append([]string(nil), args...), "--agent-session-id", activity.SessionID, "--", "albedo", "resume", activity.SessionID)
			if run(full...) == nil {
				continue
			}
		}
		_ = run(args...)
	}
	_ = run("pane", "release-agent", pane, "--source", "custom:albedo", "--agent", "albedo")
}

func (m *herdrModel) close() { close(m.changes); <-m.done }
