package tui

import (
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

// An idle session whose kernel still runs a job is not a wait: the status
// line keeps its marker and no face animates, so a job that outlives its turn
// costs the terminal nothing per second.
func TestIdleBackgroundJobStartsNoAnimation(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s", Workspace: "/work"})
	count := int64(1)
	m.Status = daemon.AgentStatus{Idle: true, KernelJobs: &count, RunningJobs: []protocol.KernelJob{
		{ID: "job-1", Command: "sleep 300", Kind: "command", StartedAt: time.Now().Add(-time.Minute).UnixMilli()},
	}}
	if m.backgroundJobCount() != 1 {
		t.Fatal("the fixture's job is not background work")
	}
	if m.animating() || m.startAnimation() != nil {
		t.Fatal("an idle background job animated a face")
	}
}
