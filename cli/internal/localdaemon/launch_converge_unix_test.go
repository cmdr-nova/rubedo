//go:build unix

// Concurrent CLI starters, and starters whose wait is cancelled, converge on
// one daemon. The launcher lock lets one starter execute the daemon at a
// time; a daemon that finds the home held exits with ExitHomeInUse, and its
// starter keeps waiting for the record of the one that holds it. A cancelled
// wait leaves the started daemon running (it is detached), so the next
// launch adopts it instead of starting another.
//
// The helper here is the daemon as the launcher sees it: it takes the home
// lock a daemon takes or exits as a contended one does, records each
// execution and whether it took the home, and publishes its record only when
// the test releases it, so every starter is waiting while the cancellations
// land.
package localdaemon

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/loginservice"
)

func init() {
	gatedStartup = func(home string) {
		//nolint:gosec // G304: opens daemon.lock in test temp directory
		file, err := os.OpenFile(filepath.Join(home, "daemon.lock"), os.O_CREATE|os.O_RDWR, 0o600)
		if err != nil {
			panic(err)
		}
		lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset + 2, Len: 510}
		held := syscall.FcntlFlock(file.Fd(), syscall.F_SETLK, &lock) == nil
		//nolint:gosec // G304: records startup attempts in test temp directory
		attempts, err := os.OpenFile(filepath.Join(home, "attempts"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			panic(err)
		}
		_, _ = fmt.Fprintln(attempts, os.Getpid(), held)
		_ = attempts.Close()
		if !held {
			os.Exit(loginservice.ExitHomeInUse)
		}
		for {
			//nolint:gosec // G703: polls release marker in test temp directory
			if _, err := os.Stat(filepath.Join(home, "release")); err == nil {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		publishAndServe(home)
	}
}

func TestStartersConvergeOnOneDaemonThatOutlivesCancelledWaits(t *testing.T) {
	for _, schedule := range []struct {
		name string
		// One starter each; true cancels its wait once a daemon was executed.
		cancelled []bool
	}{
		{"two waiting", []bool{false, false}},
		{"three, one cancelled", []bool{false, true, false}},
		{"every wait cancelled", []bool{true, true}},
	} {
		t.Run(schedule.name, func(t *testing.T) {
			scaleStartup(t)
			home := startupHelper(t, "gated")
			type outcome struct {
				index int
				pid   int
				err   error
			}
			outcomes := make(chan outcome, len(schedule.cancelled))
			cancels := make([]context.CancelFunc, len(schedule.cancelled))
			defer func() {
				for _, cancel := range cancels {
					if cancel != nil {
						cancel()
					}
				}
			}()
			for index := range schedule.cancelled {
				ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
				cancels[index] = cancel
				go func() {
					connection, err := Launch(ctx, LocalOptions{HomeDir: home})
					if err != nil {
						outcomes <- outcome{index, 0, err}
						return
					}
					connection.HTTPClient().CloseIdleConnections()
					outcomes <- outcome{index, connection.Snapshot().Pid, nil}
				}()
			}
			// Every starter is waiting on the executed daemon's record.
			owner := waitForAttempt(t, home)
			t.Cleanup(func() { _ = syscall.Kill(owner, syscall.SIGKILL) })
			for index, cancelled := range schedule.cancelled {
				if cancelled {
					cancels[index]()
				}
			}
			waiting := 0
			for _, cancelled := range schedule.cancelled {
				if cancelled {
					got := <-outcomes
					if !schedule.cancelled[got.index] || !errors.Is(got.err, context.Canceled) {
						t.Fatalf("starter %d ended before the release: %+v", got.index, got)
					}
				} else {
					waiting++
				}
			}
			if err := os.WriteFile(filepath.Join(home, "release"), nil, 0o600); err != nil {
				t.Fatal(err)
			}
			for range waiting {
				got := <-outcomes
				if got.err != nil || got.pid != owner {
					t.Fatalf("starter %d did not attach to daemon %d: %+v", got.index, owner, got)
				}
			}
			// The daemon a cancelled wait left is the one the next launch adopts.
			connection, err := Launch(t.Context(), LocalOptions{HomeDir: home})
			if err != nil {
				t.Fatal(err)
			}
			connection.HTTPClient().CloseIdleConnections()
			if got := connection.Snapshot().Pid; got != owner {
				t.Fatalf("a later launch attached to %d, not %d", got, owner)
			}
			// While a starter holds the launcher lock no other executes a
			// daemon; only a cancelled holder lets the next one try, and
			// what it executes finds the home held and is gone.
			if !slices.Contains(schedule.cancelled, true) && len(attempts(t, home)) != 1 {
				t.Fatalf("starters executed %v, not one daemon", attempts(t, home))
			}
			// A daemon that found the home held writes its attempt and then
			// exits, and its starter reaps it, so it may still be on its way
			// out when the attempt is read.
			for _, executed := range attempts(t, home) {
				if executed.pid != owner && (executed.held || !exits(executed.pid, 10*time.Second)) {
					t.Fatalf("a second daemon %+v runs beside %d", executed, owner)
				}
			}
		})
	}
}

// exits reports whether process pid is gone, or goes within limit.
func exits(pid int, limit time.Duration) bool {
	deadline := time.Now().Add(limit)
	for syscall.Kill(pid, 0) == nil {
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(10 * time.Millisecond)
	}
	return true
}

// attempts answers each daemon executed, and whether it took the home.
func attempts(t *testing.T, home string) []attempt {
	t.Helper()
	//nolint:gosec // G304: reads startup attempts log inside test temp directory
	data, err := os.ReadFile(filepath.Join(home, "attempts"))
	if err != nil {
		return nil
	}
	var executed []attempt
	for line := range strings.Lines(string(data)) {
		var pid int
		var held bool
		if _, err := fmt.Sscan(line, &pid, &held); err != nil {
			t.Fatal(err)
		}
		executed = append(executed, attempt{pid, held})
	}
	return executed
}

type attempt struct {
	pid  int
	held bool
}

// waitForAttempt answers the pid of the daemon that took the home.
func waitForAttempt(t *testing.T, home string) int {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		for _, executed := range attempts(t, home) {
			if executed.held {
				return executed.pid
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("no starter executed a daemon")
	return 0
}
