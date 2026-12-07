//go:build unix

package e2e

import (
	"context"
	"errors"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
)

// `albedo daemon` must replace a daemon that is gone, stopping, or just
// stopped instead of attaching to it: after SIGKILL leaves a stale daemon.json,
// while a shutdown is draining, and right after `daemon --stop` returns. The
// races repeat because each window is short.
func TestDaemonLaunchReplacesAnEndingDaemon(t *testing.T) {
	relaunch := func(old int, cause string) {
		t.Helper()
		cli(t, "daemon")
		snap, err := readDaemonSnapshot(suite.home)
		if err != nil {
			t.Fatal(err)
		}
		suite.daemonPID = snap.Pid
		if err := suite.conn.Refresh(t.Context()); err != nil {
			t.Fatal(err)
		}
		if snap.Pid == old {
			t.Fatalf("daemon reused the %s daemon %d instead of starting a replacement", cause, old)
		}
		cli(t, "sessions")
	}

	old := suite.daemonPID
	if err := syscall.Kill(old, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	if !awaitExit(old, 30*time.Second) {
		t.Fatal("crashed daemon process did not exit")
	}
	relaunch(old, "crashed")

	for range 5 {
		old := suite.daemonPID
		snapshot, err := readDaemonSnapshot(suite.home)
		if err != nil {
			t.Fatal(err)
		}
		current := daemon.NewConnection(snapshot, nil)
		if err = daemon.StopDaemon(t.Context(), current, false); err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		for {
			server, probeErr := daemon.ProbeServer(ctx, current)
			if ctx.Err() != nil {
				cancel()
				t.Fatal("daemon never started shutting down")
			}
			if probeErr != nil || server.State == "draining" {
				break
			}
			time.Sleep(time.Millisecond)
		}
		cancel()
		current.HTTPClient().CloseIdleConnections()
		relaunch(old, "draining")
	}

	for range 5 {
		old := suite.daemonPID
		cli(t, "daemon", "--stop")
		exited := errors.Is(syscall.Kill(old, 0), syscall.ESRCH)
		// Relaunch first so a failure leaves a daemon for later scenarios.
		relaunch(old, "stopped")
		if !exited {
			t.Fatalf("daemon --stop returned while daemon %d was still running", old)
		}
	}
}
