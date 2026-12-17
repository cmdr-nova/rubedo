package tui

import (
	"fmt"
	"slices"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

func TestBackgroundJobCountAndRowsNestChildrenUnderCells(t *testing.T) {
	started := time.Now().Add(-2 * time.Minute).UnixMilli()
	cellID := "sess-1/call-1"
	count := int64(1)
	m := ChatModel{Status: daemon.AgentStatus{
		KernelJobs: &count,
		RunningJobs: []protocol.KernelJob{
			{ID: cellID, Command: "watch CI pipelines", Kind: "cell", StartedAt: started},
			{ID: "job-1", Command: "cargo test --release", Kind: "command", ParentID: &cellID, StartedAt: started + 5000},
		},
	}}

	if got := m.backgroundJobCount(); got != 1 {
		t.Fatalf("backgroundJobCount() = %d, want 1", got)
	}
	if got := m.agedJobCommands(); !slices.Equal(got, []string{"watch CI pipelines"}) {
		t.Fatalf("agedJobCommands() = %q, want [watch CI pipelines]", got)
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

// The daemon lists jobs by random id, so a job starting or ending reorders
// the list; the action row must name the same jobs in the same order anyway.
func TestRunningJobCommandsListEveryCommandOldestFirst(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		count := rapid.IntRange(0, 6).Draw(t, "count")
		var jobs []protocol.KernelJob
		var want []string
		for i := range count {
			job := protocol.KernelJob{
				ID:        rapid.StringMatching(`[0-9a-f]{8}`).Draw(t, "id"),
				Command:   fmt.Sprintf("cmd %d", i),
				Kind:      rapid.SampledFrom([]string{"cell", "command"}).Draw(t, "kind"),
				StartedAt: int64(1000 + i),
			}
			jobs = append(jobs, job)
			if job.Kind == "command" {
				want = append(want, job.Command)
			}
		}
		shuffled := rapid.Permutation(jobs).Draw(t, "listed order")
		m := ChatModel{Status: daemon.AgentStatus{RunningJobs: shuffled}}
		if got := m.runningJobCommands(); !slices.Equal(got, want) {
			t.Fatalf("runningJobCommands() = %q, want %q", got, want)
		}
	})
}
