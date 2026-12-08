// Controlled subprocesses reproduce slow startup, stalls and death without
// relying on the machine's migration speed or touching a running daemon.
package localdaemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestStartupHelperProcess(t *testing.T) {
	mode := os.Getenv("ALBEDO_STARTUP_TEST_HELPER")
	if mode == "" {
		return
	}
	enterHelperGate()
	go exitWithOwner()
	if scale, err := strconv.Atoi(os.Getenv("ALBEDO_STARTUP_TEST_SCALE")); err == nil {
		startupScale = time.Duration(scale)
	}
	home := os.Getenv("ALBEDO_HOME")
	if err := os.WriteFile(filepath.Join(home, "helper.pid"), []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil { //nolint:gosec // G703: test helper home from test env
		panic(err)
	}
	if mode == "exit" {
		fmt.Println("controlled startup failure")
		os.Exit(42)
	}
	if strings.HasPrefix(mode, "reused-port") {
		serveOnRecordedPort(home, mode)
	}
	if mode == "gated" && gatedStartup != nil {
		gatedStartup(home)
	}
	if mode == "progress" {
		for range 5 {
			fmt.Println("startup: controlled progress")
			time.Sleep(startupDelay(time.Second))
		}
		publishAndServe(home)
	}
	for {
		time.Sleep(time.Second)
	}
}

// gatedStartup is the "gated" helper, where the platform can hold the home
// lock a daemon holds.
var gatedStartup func(home string)

// publishAndServe publishes a ready daemon's record and serves its /server.
func publishAndServe(home string) {
	listener, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	snapshot := fmt.Sprintf(`{"port":%d,"pid":%d,"token":"token","version":4,"build":"verified-build","digest":"verified-digest","instance_id":"instance-a"}`, listener.Addr().(*net.TCPAddr).Port, os.Getpid())
	if err := os.WriteFile(filepath.Join(home, "daemon.json.tmp"), []byte(snapshot), 0o600); err != nil { //nolint:gosec // G703: test helper home from test env
		panic(err)
	}
	if err := os.Rename(filepath.Join(home, "daemon.json.tmp"), filepath.Join(home, "daemon.json")); err != nil { //nolint:gosec // G703: test helper home from test env
		panic(err)
	}
	server := &http.Server{
		ReadHeaderTimeout: time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("Authorization") != "Bearer token" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			_, _ = fmt.Fprint(w, readyServer)
		}),
	}
	_ = server.Serve(listener)
}

// exitWithOwner ends the helper once the test process that started it is
// gone. The helper runs detached, and a test that returns before the helper
// records its pid (a cancelled launch) cannot kill it from its cleanup.
func exitWithOwner() {
	owner, err := strconv.Atoi(os.Getenv("ALBEDO_STARTUP_TEST_OWNER"))
	if err != nil {
		panic("the startup helper has no owner: " + err.Error())
	}
	process, err := os.FindProcess(owner)
	if err != nil {
		os.Exit(0)
	}
	for process.Signal(syscall.Signal(0)) == nil {
		time.Sleep(200 * time.Millisecond)
	}
	os.Exit(0)
}

// serveOnRecordedPort is a daemon that binds the port a dead daemon's
// daemon.json names before it publishes its own record.
func serveOnRecordedPort(home, mode string) {
	sameToken := mode == "reused-port-same-token"
	webhook := mode == "reused-port-webhook"
	data, err := os.ReadFile(filepath.Join(home, "daemon.json")) //nolint:gosec // G304: test helper home from test env
	if err != nil {
		panic(err)
	}
	var old struct {
		Port int `json:"port"`
	}
	if err = json.Unmarshal(data, &old); err != nil {
		panic(err)
	}
	listener, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", fmt.Sprintf("127.0.0.1:%d", old.Port))
	if err != nil {
		panic(err)
	}
	probed := make(chan struct{}, 1)
	var ready atomic.Bool
	body := readyServer
	if sameToken {
		body = fmt.Sprintf(`{"pid":%d,`, os.Getpid()) + readyServer[1:]
	}
	go func() {
		server := &http.Server{
			ReadHeaderTimeout: time.Second,
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if webhook && !ready.Load() {
					w.WriteHeader(http.StatusNotFound)
					_, _ = fmt.Fprint(w, `{"status":404,"code":"not_found","detail":"route is not on the webhook intake"}`)
					select {
					case probed <- struct{}{}:
					default:
					}
					return
				}
				if r.Header.Get("Authorization") != "Bearer token" {
					w.WriteHeader(http.StatusUnauthorized)
					return
				}
				_, _ = fmt.Fprint(w, body)
				select {
				case probed <- struct{}{}:
				default:
				}
			}),
		}
		_ = server.Serve(listener)
	}()
	if sameToken || webhook {
		<-probed
	} else {
		time.Sleep(startupDelay(time.Second))
	}
	ready.Store(true)
	snapshot := fmt.Sprintf(`{"port":%d,"pid":%d,"token":"token","version":4,"build":"verified-build","digest":"verified-digest","instance_id":"instance-a"}`, old.Port, os.Getpid())
	if err := os.WriteFile(filepath.Join(home, "daemon.json.tmp"), []byte(snapshot), 0o600); err != nil { //nolint:gosec // G703: test helper home from test env
		panic(err)
	}
	if err := os.Rename(filepath.Join(home, "daemon.json.tmp"), filepath.Join(home, "daemon.json")); err != nil { //nolint:gosec // G703: test helper home from test env
		panic(err)
	}
	for {
		time.Sleep(time.Second)
	}
}

// scaleStartup runs this test's startup budgets, and its helper's, ten times faster.
func scaleStartup(t *testing.T) {
	t.Helper()
	scaleStartupBy(t, 10)
}

func scaleStartupBy(t *testing.T, factor int) {
	t.Helper()
	startupScale = time.Duration(factor)
	t.Cleanup(func() { startupScale = 1 })
	t.Setenv("ALBEDO_STARTUP_TEST_SCALE", strconv.Itoa(factor))
}

func startupHelper(t *testing.T, mode string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("executable wrapper requires Unix")
	}
	openHelperGate(t)
	home := t.TempDir()
	t.Setenv("ALBEDO_SYSTEMCTL", filepath.Join(home, "no-systemctl"))
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	wrapper := filepath.Join(t.TempDir(), "daemon")
	script := fmt.Sprintf("#!/bin/sh\nexec '%s' -test.run='^TestStartupHelperProcess$'\n", strings.ReplaceAll(executable, "'", "'\"'\"'"))
	if err := os.WriteFile(wrapper, []byte(script), 0o700); err != nil { //nolint:gosec // G306: executable test wrapper script
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_DAEMON", wrapper)
	t.Setenv("ALBEDO_STARTUP_TEST_HELPER", mode)
	t.Setenv("ALBEDO_STARTUP_TEST_OWNER", strconv.Itoa(os.Getpid()))
	return home
}

// Two launchers wait on one progressing daemon and both attach. How long a
// logging daemon may take is TestStartupStallsOnlyAfterTheIdleBudget's.
func TestLaunchWaitsForAProgressingDaemon(t *testing.T) {
	scaleStartup(t)
	home := startupHelper(t, "progress")
	ctx, cancel := context.WithTimeout(t.Context(), 75*time.Second)
	defer cancel()
	finished := make(chan error, 2)
	for range 2 {
		go func() {
			connection, err := Launch(ctx, LocalOptions{HomeDir: home})
			if err == nil {
				connection.HTTPClient().CloseIdleConnections()
			}
			finished <- err
		}()
	}
	for range 2 {
		if err := <-finished; err != nil {
			t.Errorf("healthy progressing daemon did not finish startup: %v", err)
		}
	}
}

// A SIGKILLed daemon leaves its daemon.json behind, and its replacement may
// bind the same port before it publishes a record of its own. The old record
// then reaches a replacement with either a different token or a different pid.
func TestLaunchWaitsOutADeadDaemonsRecordWhenItsPortIsReused(t *testing.T) {
	for _, mode := range []string{"reused-port", "reused-port-same-token", "reused-port-webhook"} {
		t.Run(mode, func(t *testing.T) {
			scaleStartup(t)
			home := startupHelper(t, mode)
			listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			port := listener.Addr().(*net.TCPAddr).Port
			_ = listener.Close()
			token := "old"
			if mode == "reused-port-same-token" {
				token = "token"
			}
			stale := fmt.Sprintf(`{"port":%d,"pid":%d,"token":%q,"version":4,"build":"verified-build","digest":"verified-digest"}`, port, os.Getpid()+1<<20, token)
			if err = os.WriteFile(filepath.Join(home, "daemon.json"), []byte(stale), 0o600); err != nil {
				t.Fatal(err)
			}
			connection, err := Launch(t.Context(), LocalOptions{HomeDir: home})
			if err != nil {
				t.Fatalf("the dead daemon's record was mistaken for the replacement's: %v", err)
			}
			connection.HTTPClient().CloseIdleConnections()
			if got := connection.Snapshot().Token; got != "token" {
				t.Fatalf("attached with token %q", got)
			}

			helperPid, err := os.ReadFile(filepath.Join(home, "helper.pid")) //nolint:gosec // G304: test temp dir path
			if err != nil {
				t.Fatal(err)
			}
			want, err := strconv.Atoi(string(helperPid))
			if err != nil {
				t.Fatal(err)
			}
			if got := connection.Snapshot().Pid; got != want {
				t.Fatalf("attached with stale pid %d instead of replacement %d", got, want)
			}
		})
	}
}

// The launcher's wiring of the stall: the budget itself is
// TestStartupStallsOnlyAfterTheIdleBudget's, so this one runs it shortest.
func TestLaunchReportsStalledStartup(t *testing.T) {
	scaleStartupBy(t, 100)
	home := startupHelper(t, "stall")
	_, err := Launch(t.Context(), LocalOptions{HomeDir: home})
	var local *LocalError
	if !errors.As(err, &local) || local.Kind != StartupFailed || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("stalled startup lost its deadline: %v", err)
	}
	if !strings.Contains(err.Error(), "made no log progress") || !strings.Contains(err.Error(), filepath.Join(home, "daemon.log")) {
		t.Fatalf("stalled startup lost its log diagnostic: %v", err)
	}
}

func TestLaunchStartupCancellationAndDeath(t *testing.T) {
	t.Run("deadline", func(t *testing.T) {
		home := startupHelper(t, "stall")
		ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
		defer cancel()
		_, err := Launch(ctx, LocalOptions{HomeDir: home})
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("caller deadline lost: %v", err)
		}
	})
	t.Run("cancellation", func(t *testing.T) {
		home := startupHelper(t, "stall")
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		timer := time.AfterFunc(100*time.Millisecond, cancel)
		defer timer.Stop()
		_, err := Launch(ctx, LocalOptions{HomeDir: home})
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("caller cancellation lost: %v", err)
		}
	})
	t.Run("cancellation during the service check", func(t *testing.T) {
		for delay := range 6 {
			home := startupHelper(t, "stall")
			ctx, cancel := context.WithCancel(t.Context())
			timer := time.AfterFunc(time.Duration(delay)*time.Millisecond, cancel)
			_, err := Launch(ctx, LocalOptions{HomeDir: home})
			timer.Stop()
			cancel()
			if !errors.Is(err, context.Canceled) {
				t.Fatalf("cancelled after %d ms, got %v", delay, err)
			}
		}
	})
	t.Run("death", func(t *testing.T) {
		home := startupHelper(t, "exit")
		_, err := Launch(t.Context(), LocalOptions{HomeDir: home})
		var local *LocalError
		if !errors.As(err, &local) || local.Kind != StartupFailed || !strings.Contains(err.Error(), "controlled startup failure") {
			t.Fatalf("startup death lost its log: %v", err)
		}
	})
}
