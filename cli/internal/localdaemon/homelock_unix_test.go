//go:build unix

// Replacing a refused endpoint waits for its recorded owner to release the
// home lock. These tests need another process: fcntl locks never conflict
// with their own process, and a reused pid is any other live process.
package localdaemon

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
)

func TestEndpointGoneClassifiesClosedProbe(t *testing.T) {
	for _, test := range []struct {
		err  error
		name string
		gone bool
	}{
		{name: "refused", err: syscall.ECONNREFUSED, gone: true},
		{name: "reset", err: syscall.ECONNRESET, gone: true},
		{name: "eof", err: io.EOF, gone: true},
		{name: "broken pipe", err: &net.OpError{Op: "write", Net: "tcp", Err: os.NewSyscallError("write", syscall.EPIPE)}, gone: true},
		{name: "closed keep-alive", err: &url.Error{Op: "Get", URL: "http://127.0.0.1:1/server", Err: errors.New("http: server closed idle connection")}, gone: true},
		{name: "other", err: errors.New("connection timed out"), gone: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := endpointGone(test.err); got != test.gone {
				t.Fatalf("endpointGone(%v) = %v, want %v", test.err, got, test.gone)
			}
		})
	}
}

func TestHomeLockHelperProcess(t *testing.T) {
	home := os.Getenv("ALBEDO_HOME_LOCK_HELPER")
	if home == "" {
		return
	}
	//nolint:gosec // G304: opens daemon.lock in test temp directory passed via env
	file, err := os.OpenFile(filepath.Join(home, "daemon.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		panic(err)
	}
	// The range SQLite's BEGIN EXCLUSIVE write-locks.
	lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset + 2, Len: 510}
	if err := syscall.FcntlFlock(file.Fd(), syscall.F_SETLK, &lock); err != nil {
		panic(err)
	}
	fmt.Println("held")
	_, _ = io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

// holdHomeLock returns the pid of a process holding home's daemon lock until
// the test ends.
func holdHomeLock(t *testing.T, home string) int {
	t.Helper()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	//nolint:gosec // G204: re-execs current test binary for home-lock helper process
	cmd := exec.CommandContext(t.Context(), executable, "-test.run=^TestHomeLockHelperProcess$")
	cmd.Env = append(os.Environ(), "ALBEDO_HOME_LOCK_HELPER="+home)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = stdin.Close()
		_ = cmd.Wait()
	})
	if line, err := bufio.NewReader(stdout).ReadString('\n'); line != "held\n" {
		t.Fatalf("home lock helper did not take the lock: %q, %v", line, err)
	}
	return cmd.Process.Pid
}

func TestDiscoveryTellsStaleRecordFromLiveOwner(t *testing.T) {
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	refused := listener.Addr().(*net.TCPAddr).Port
	_ = listener.Close()
	// pid 1 is always alive and, owned by root, answers kill(1, 0) with EPERM:
	// what a recorded pid looks like once another process has reused it.
	for _, test := range []struct {
		name  string
		owner bool
		held  bool
	}{
		{name: "reused pid"},
		{name: "home held by another process", owner: true},
		{name: "home held by the recorded daemon", owner: true, held: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			home := t.TempDir()
			pid := 1
			if test.owner {
				holder := holdHomeLock(t, home)
				if test.held {
					pid = holder
				}
			}
			writeDiscovery(t, home, daemon.ConnectionSnapshot{Pid: pid, Port: refused, Token: "token", Version: daemon.ProtocolVersion})
			found, err := Discover(t.Context(), home)
			if err != nil || found.Kind != Stale {
				t.Fatalf("refused endpoint was not stale: %+v, %v", found, err)
			}
			if held := ownsHome(home, pid); held != test.held {
				t.Fatalf("recorded pid holds the home lock: %t, want %t", held, test.held)
			}
		})
	}
}

// A crashed daemon's port can be bound again by any process, including
// another daemon that refuses this record's token or reports its own pid. That
// answer says nothing about the home once the recorded daemon has exited and
// released the home lock; while something holds the lock it stays a failure.
func TestDiscoveryTreatsAnotherAnswerAtADeadDaemonsPortAsStale(t *testing.T) {
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	//nolint:gosec // G204: re-execs current test binary to obtain a guaranteed-dead PID
	exited := exec.CommandContext(t.Context(), executable, "-test.run=^$")
	if err := exited.Run(); err != nil {
		t.Fatal(err)
	}
	dead := exited.Process.Pid
	for _, test := range []struct {
		answer  func(http.ResponseWriter)
		name    string
		refusal LocalErrorKind
	}{
		{name: "refused token", answer: func(w http.ResponseWriter) {
			w.WriteHeader(http.StatusUnauthorized)
		}, refusal: AuthenticationFailed},
		{name: "another pid", answer: func(w http.ResponseWriter) {
			_, _ = fmt.Fprintf(w, `{"pid":%d,`+readyServer[1:], os.Getpid())
		}, refusal: InvalidDiscovery},
	} {
		for _, held := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s held=%t", test.name, held), func(t *testing.T) {
				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { test.answer(w) }))
				defer server.Close()
				home := t.TempDir()
				if held {
					holdHomeLock(t, home)
				}
				snapshot := daemon.ConnectionSnapshot{Pid: dead, Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: daemon.ProtocolVersion, Build: "verified-build"}
				writeDiscovery(t, home, snapshot)
				found, err := Discover(t.Context(), home)
				if !held {
					if err != nil || found.Kind != Stale || found.Snapshot != snapshot {
						t.Fatalf("dead daemon's record was not stale: %+v, %v", found, err)
					}
					return
				}
				if failure, ok := errors.AsType[*LocalError](err); !ok || failure.Kind != test.refusal || found.Kind == Stale {
					t.Fatalf("held home lost its refusal: %+v, %v", found, err)
				}
			})
		}
	}
}

// A real daemon normally exits before cancellation can reach the stop wait.
func TestUpgradeCancellationAfterShutdownDoesNotLaunchReplacement(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_SYSTEMCTL", filepath.Join(home, "no-systemctl"))
	owner := holdHomeLock(t, home)
	executable := filepath.Join(t.TempDir(), "replacement")
	if err := os.WriteFile(executable, []byte("#!/bin/sh\n: > \"$ALBEDO_HOME/replacement-started\"\n"), 0o700); err != nil { //nolint:gosec // G306: test daemon wrapper script must be executable
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_DAEMON", executable)
	shutdownAcknowledged := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/server":
			_, _ = fmt.Fprint(w, readyServer)
		case "/server/shutdown":
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"instance_id":"instance-a","state":"draining"}`)
			w.(http.Flusher).Flush()
			close(shutdownAcknowledged)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	snapshot := daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Pid: owner, Token: "token", Version: daemon.ProtocolVersion, Build: "verified-build", Digest: "verified-digest", InstanceID: "instance-a"}
	writeDiscovery(t, home, snapshot)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	finished := make(chan error, 1)
	go func() {
		_, err := Upgrade(ctx, LocalOptions{HomeDir: home}, snapshot)
		finished <- err
	}()
	select {
	case <-shutdownAcknowledged:
	case <-time.After(30 * time.Second):
		t.Fatal("upgrade did not request shutdown")
	}
	// The acknowledged owner deliberately keeps the home lock, holding Upgrade
	// in its exit wait until the caller cancels.
	select {
	case err := <-finished:
		t.Fatalf("upgrade returned before the live process exited: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	cancel()
	select {
	case err := <-finished:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("upgrade lost cancellation: %v", err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("upgrade did not cancel its exit wait")
	}
	if _, err := os.Stat(filepath.Join(home, "replacement-started")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("canceled upgrade launched a replacement: %v", err)
	}
}

// A launch hands over only to a standby of its own build that still runs.
// Records are filed by the digest's first 16 characters, so another build
// sharing that prefix must be told apart by the full digest.
func TestALaunchPicksOnlyALiveStandbyOfItsOwnBuild(t *testing.T) {
	own := "0123456789abcdef" + strings.Repeat("a", 48)
	dead := exec.CommandContext(t.Context(), "true")
	if err := dead.Run(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name   string
		record string
		want   bool
	}{
		{"own build, running", fmt.Sprintf(`{"pid":%d,"digest":%q}`, os.Getpid(), own), true},
		{"another build under the same prefix", fmt.Sprintf(`{"pid":%d,"digest":%q}`, os.Getpid(), "0123456789abcdef"+strings.Repeat("b", 48)), false},
		{"own build, gone", fmt.Sprintf(`{"pid":%d,"digest":%q}`, dead.Process.Pid, own), false},
		{"no pid", fmt.Sprintf(`{"digest":%q}`, own), false},
		{"unreadable", `{`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base := t.TempDir()
			if err := os.WriteFile(filepath.Join(base, own[:16]+".json"), []byte(tc.record), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, alive := liveStandby(base, own); alive != tc.want {
				t.Fatalf("record %s: picked %v, want %v", tc.record, alive, tc.want)
			}
		})
	}
}
