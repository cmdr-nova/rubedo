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
	armed := filepath.Join(directory, "armed")
	script := `trap 'echo stopped > "$0"; exit 0' TERM; : > "$1"; while :; do sleep 0.05; done`
	// The start waits for readiness until its context ends. Ending it stands
	// in for webGrace, once the child can catch the signal: a loaded host can
	// take longer to start the shell than any fixed wait.
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	neverReady := func(int) bool {
		if _, err := os.Stat(armed); err == nil {
			cancel()
		}
		return false
	}
	finished := make(chan error, 1)
	go func() {
		finished <- startExecutable(ctx, shell, []string{"-c", script, stopped, armed}, nil, filepath.Join(directory, "log"), neverReady)
	}()
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("a start that never became ready succeeded")
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the failed start did not return")
	}
	if data, err := os.ReadFile(stopped); err != nil || string(data) != "stopped\n" { //nolint:gosec // G304: test temp dir path
		t.Fatalf("the child was not asked to stop: %q, %v", data, err)
	}
}
