package cli

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// A detached start that never becomes ready ends its own child, through the
// child's process handle, and returns once the child is reaped.
func TestAFailedStartStopsItsChild(t *testing.T) {
	shell, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no shell")
	}
	directory := t.TempDir()
	stopped := filepath.Join(directory, "stopped")
	script := `trap 'echo stopped > "$0"; exit 0' TERM; while :; do sleep 0.05; done`
	// The start waits for readiness until its context ends; a short context
	// stands in for webGrace.
	ctx, cancel := context.WithTimeout(t.Context(), 300*time.Millisecond)
	defer cancel()
	finished := make(chan error, 1)
	go func() {
		finished <- startExecutable(ctx, shell, []string{"-c", script, stopped}, nil, filepath.Join(directory, "log"), func(int) bool { return false })
	}()
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("a start that never became ready succeeded")
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the failed start did not return")
	}
	if data, err := os.ReadFile(stopped); err != nil || string(data) != "stopped\n" {
		t.Fatalf("the child was not asked to stop: %q, %v", data, err)
	}
}
