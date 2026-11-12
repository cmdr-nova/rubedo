package tui

import (
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

func TestBackgroundJobCountAndRowsNestChildrenUnderCells(t *testing.T) {
	started := time.Now().Add(-2 * time.Minute).UnixMilli()
	cellID := "sess-1/call-1"
	count := int64(1)
	m := ChatModel{
		Status: daemon.AgentStatus{
			KernelJobs: &count,
			RunningJobs: []protocol.KernelJob{
				{
					ID:        cellID,
					Command:   "watch CI pipelines",
					Kind:      "cell",
					StartedAt: started,
				},
				{
					ID:        "job-1",
					Command:   "cargo test --release",
					Kind:      "command",
					ParentID:  &cellID,
					StartedAt: started + 5000,
				},
			},
		},
	}

	if got := m.backgroundJobCount(); got != 1 {
		t.Fatalf("backgroundJobCount() = %d, want 1", got)
	}
	if got := m.agedJobCommand(); got != "watch CI pipelines" {
		t.Fatalf("agedJobCommand() = %q, want %q", got, "watch CI pipelines")
	}
	rows := m.jobRows()
	if len(rows) != 2 {
		t.Fatalf("len(jobRows()) = %d, want 2: %+v", len(rows), rows)
	}
	if rows[0].Text != "watch CI pipelines" || rows[1].Text != "  └ cargo test --release" {
		t.Fatalf("unexpected jobRows: %+v", rows)
	}

	m.Status.RunningJobs = m.Status.RunningJobs[1:]
	if got := m.backgroundJobCount(); got != 1 {
		t.Fatalf("promoted backgroundJobCount() = %d, want 1", got)
	}
	promoted := m.jobRows()
	if len(promoted) != 1 || promoted[0].Text != "cargo test --release" {
		t.Fatalf("unexpected promoted jobRows: %+v", promoted)
	}
}

func TestRunningJobCommandSkipsCells(t *testing.T) {
	m := ChatModel{
		Status: daemon.AgentStatus{
			RunningJobs: []protocol.KernelJob{
				{ID: "sess/c1", Command: "older background cell", Kind: "cell"},
				{ID: "job-2", Command: "go test ./...", Kind: "command"},
			},
		},
	}
	if got := m.runningJobCommand(); got != "go test ./..." {
		t.Fatalf("runningJobCommand() = %q, want %q", got, "go test ./...")
	}
}
