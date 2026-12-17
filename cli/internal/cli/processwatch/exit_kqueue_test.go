//go:build darwin || dragonfly || freebsd || netbsd || openbsd

package processwatch

import (
	"errors"
	"os/exec"
	"testing"
	"time"
)

// The exit watch reports an exit that happens after it was opened, even
// before Wait, and reports none for a process that keeps running. It sees
// the exit of a child that is not yet reaped, which a PID check misses.
func TestTheExitWatchSeesTheExit(t *testing.T) {
	process := exec.CommandContext(t.Context(), "sleep", "60")
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = process.Process.Kill(); _ = process.Wait() })
	watch, err := WatchExit(process.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = watch.Close() }()
	// A short wait is enough to show the running process has not exited.
	if watch.Wait(100 * time.Millisecond) {
		t.Fatal("a running process read as exited")
	}
	if err := process.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	// The child stays a zombie until Wait below reaps it.
	if !watch.Wait(10 * time.Second) {
		t.Fatal("the exit was not reported")
	}
	_ = process.Wait()
	if _, err := WatchExit(process.Process.Pid); !errors.Is(err, ErrGone) {
		t.Fatalf("a reaped process returned %v", err)
	}
}
