// Controlled subprocesses reproduce slow startup, stalls and death without
// relying on the machine's migration speed or touching a running daemon.
package localdaemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

func TestStartupHelperProcess(t *testing.T) {
	mode := os.Getenv("ALBEDO_STARTUP_TEST_HELPER")
	if mode == "" {
		return
	}
	child := enterHelperGate()
	if mode == "service-check" {
		child.report(false)
		<-child.released
		return
	}
	if scale, err := strconv.Atoi(os.Getenv("ALBEDO_STARTUP_TEST_SCALE")); err == nil {
		startupScale = time.Duration(scale)
	}
	home := os.Getenv("ALBEDO_HOME")
	root, err := os.OpenRoot(home)
	if err != nil {
		panic(err)
	}
	err = root.WriteFile("helper.pid", []byte(strconv.Itoa(os.Getpid())), 0o600)
	_ = root.Close()
	if err != nil {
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
		gatedStartup(home, child)
	}
	if mode == "progress" {
		fmt.Println("startup: controlled progress")
		child.report(true)
		<-child.released
		publishAndServe(home)
		return
	}
	child.report(true)
	<-child.released
}

// gatedStartup is the "gated" helper, where the platform can hold the home
// lock a daemon holds.
var gatedStartup func(home string, child *startupChild)

func publishReadyRecord(home string, port int) {
	root, err := os.OpenRoot(home)
	if err != nil {
		panic(err)
	}
	defer func() { _ = root.Close() }()
	snapshot := fmt.Sprintf(`{"port":%d,"pid":%d,"token":"token","version":5,"build":"verified-build","digest":"verified-digest","instance_id":"instance-a"}`, port, os.Getpid())
	if err := root.WriteFile("daemon.json.tmp", []byte(snapshot), 0o600); err != nil {
		panic(err)
	}
	if err := root.Rename("daemon.json.tmp", "daemon.json"); err != nil {
		panic(err)
	}
}

// publishAndServe publishes a ready daemon's record and serves its /server.
func publishAndServe(home string) {
	listener, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	publishReadyRecord(home, listener.Addr().(*net.TCPAddr).Port)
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

// serveOnRecordedPort is a daemon that binds the port a dead daemon's
// daemon.json names before it publishes its own record.
func serveOnRecordedPort(home, mode string) {
	sameToken := mode == "reused-port-same-token"
	webhook := mode == "reused-port-webhook"
	data, err := fs.ReadFile(os.DirFS(filepath.Clean(home)), "daemon.json")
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
	served := make(chan struct{})
	go func() {
		defer close(served)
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
				} else {
					_, _ = fmt.Fprint(w, body)
				}
				select {
				case probed <- struct{}{}:
				default:
				}
			}),
		}
		_ = server.Serve(listener)
	}()
	select {
	case <-probed:
	case <-served:
		panic("replacement listener stopped before serving the stale discovery")
	}
	ready.Store(true)
	publishReadyRecord(home, old.Port)
	<-served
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
	home, _ := startupHelperWithGate(t, mode)
	return home
}

func startupHelperWithGate(t *testing.T, mode string) (string, *startupGate) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("executable wrapper requires Unix")
	}
	home := t.TempDir()
	gate := openHelperGate(t)
	t.Setenv("ALBEDO_SYSTEMCTL", filepath.Join(home, "no-systemctl"))
	t.Setenv("ALBEDO_LAUNCHCTL", filepath.Join(home, "no-launchctl"))
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	wrapper := filepath.Join(t.TempDir(), "daemon")
	script := fmt.Sprintf("#!/bin/sh\nexec '%s' -test.run='^TestStartupHelperProcess$'\n", strings.ReplaceAll(executable, "'", "'\"'\"'"))
	testutil.WriteExecutable(t, wrapper, script)
	t.Setenv("ALBEDO_DAEMON", wrapper)
	t.Setenv("ALBEDO_STARTUP_TEST_HELPER", mode)
	return home, gate
}

// Two launchers wait on one progressing daemon and both attach. How long a
// logging daemon may take is TestStartupStallsOnlyAfterTheIdleBudget's.
func TestLaunchWaitsForAProgressingDaemon(t *testing.T) {
	scaleStartup(t)
	home, gate := startupHelperWithGate(t, "progress")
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
	gate.await(t).peer.release(t)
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
			stale := fmt.Sprintf(`{"port":%d,"pid":%d,"token":%q,"version":5,"build":"verified-build","digest":"verified-digest"}`, port, os.Getpid()+1<<20, token)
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

			helperPid := testutil.ReadFile(t, filepath.Join(home, "helper.pid"))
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
		home, gate := startupHelperWithGate(t, "stall")
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		result := make(chan error, 1)
		go func() {
			_, err := Launch(ctx, LocalOptions{HomeDir: home})
			result <- err
		}()
		gate.await(t)
		cancel()
		if err := <-result; !errors.Is(err, context.Canceled) {
			t.Fatalf("caller cancellation lost: %v", err)
		}
	})
	t.Run("cancellation during the service check", func(t *testing.T) {
		home, gate := startupHelperWithGate(t, "stall")
		manager := filepath.Join(t.TempDir(), "blocked-manager")
		testutil.WriteExecutable(t, manager, "#!/bin/sh\nALBEDO_STARTUP_TEST_HELPER=service-check exec \"$ALBEDO_DAEMON\"\n")
		t.Setenv("ALBEDO_SYSTEMCTL", manager)
		t.Setenv("ALBEDO_LAUNCHCTL", manager)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		result := make(chan error, 1)
		go func() {
			_, err := Launch(ctx, LocalOptions{HomeDir: home})
			result <- err
		}()
		if gate.await(t).held {
			t.Fatal("launch passed the blocked service check")
		}
		cancel()
		if err := <-result; !errors.Is(err, context.Canceled) {
			t.Fatalf("service check lost cancellation: %v", err)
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

// A startup helper connects before touching its home. The parent closes the
// listener and signals EOF before removing the home, then waits for the
// helpers to exit. A helper that starts after cleanup cannot enter.
type startupGate struct {
	started chan startupNotice
}

type startupNotice struct {
	peer *startupPeer
	pid  int
	held bool
}

type startupPeer struct {
	conn *net.TCPConn
	done chan struct{}
}

func openHelperGate(t *testing.T) *startupGate {
	t.Helper()
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_STARTUP_TEST_GATE", listener.Addr().String())
	gate := &startupGate{started: make(chan startupNotice, 16)}
	stopping := make(chan struct{})
	accepted := make(chan []*startupPeer, 1)
	go func() {
		var peers []*startupPeer
		defer func() { accepted <- peers }()
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			peer := &startupPeer{conn: conn.(*net.TCPConn), done: make(chan struct{})}
			peers = append(peers, peer)
			go peer.watch(gate.started, stopping)
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		close(stopping)
		peers := <-accepted
		for _, peer := range peers {
			_ = peer.conn.CloseWrite()
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		for _, peer := range peers {
			select {
			case <-peer.done:
			case <-ctx.Done():
				_ = peer.conn.Close()
				t.Error("a startup helper outlived its test")
			}
		}
	})
	return gate
}

func (p *startupPeer) watch(started chan<- startupNotice, stopping <-chan struct{}) {
	defer close(p.done)
	defer func() { _ = p.conn.Close() }()
	if _, err := p.conn.Write([]byte{1}); err != nil {
		return
	}
	notice := startupNotice{peer: p}
	if _, err := fmt.Fscan(p.conn, &notice.pid, &notice.held); err == nil {
		select {
		case started <- notice:
		case <-stopping:
		}
		_, _ = io.Copy(io.Discard, p.conn)
	}
}

func (g *startupGate) await(t *testing.T) startupNotice {
	t.Helper()
	select {
	case notice := <-g.started:
		return notice
	case <-time.After(10 * time.Second):
		t.Fatal("startup helper did not report entering")
		return startupNotice{}
	}
}

func (p *startupPeer) release(t *testing.T) {
	t.Helper()
	if _, err := p.conn.Write([]byte{1}); err != nil {
		t.Fatal(err)
	}
}

type startupChild struct {
	conn     net.Conn
	released chan struct{}
}

func enterHelperGate() *startupChild {
	conn, err := (&net.Dialer{}).DialContext(context.Background(), "tcp4", os.Getenv("ALBEDO_STARTUP_TEST_GATE"))
	if err != nil {
		os.Exit(0)
	}
	var ready [1]byte
	if _, err := io.ReadFull(conn, ready[:]); err != nil {
		os.Exit(0)
	}
	child := &startupChild{conn: conn, released: make(chan struct{})}
	go func() {
		var command [1]byte
		if _, err := io.ReadFull(conn, command[:]); err == nil {
			close(child.released)
			_, _ = io.Copy(io.Discard, conn)
		}
		os.Exit(0)
	}()
	return child
}

func (h *startupChild) report(held bool) {
	if _, err := fmt.Fprintln(h.conn, os.Getpid(), held); err != nil {
		os.Exit(0)
	}
}

// TestStartupStallsOnlyAfterTheIdleBudget replays generated startup timelines
// on a fake clock: steps of up to twenty seconds, some of which grow the daemon's
// log. A launcher reports a stall only once the log has not grown for the idle
// budget, so a slow migration that keeps logging is never cut off, and it
// reports one at the first check a check interval and a step after the budget,
// so a hung daemon is not waited on forever.
func TestStartupStallsOnlyAfterTheIdleBudget(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		file, err := os.CreateTemp(t.TempDir(), "albedo-stall-*.log")
		if err != nil {
			rt.Fatal(err)
		}
		defer func() { _ = file.Close() }()
		log := file.Name()
		_, _ = file.WriteString("boot\n")
		now := time.Unix(1_000_000, 0)
		progress := startupProgress{logPath: log, logSize: 5, lastProgress: now, now: func() time.Time { return now }}
		lastGrowth, lastCheck := now, time.Time{}
		const maxStep = 20 * time.Second
		for range rapid.IntRange(1, 60).Draw(rt, "steps") {
			now = now.Add(rapid.SampledFrom([]time.Duration{0, 100 * time.Millisecond, 249 * time.Millisecond, time.Second, 5 * time.Second, maxStep, maxStep}).Draw(rt, "step"))
			if rapid.IntRange(0, 4).Draw(rt, "grow") == 0 {
				if _, err := file.WriteString("startup: progress\n"); err != nil {
					rt.Fatal(err)
				}
				lastGrowth = now
			}
			idle := now.Sub(lastGrowth)
			// A call within 250ms of the last check answers false
			// unchecked; callers stop at the first stall.
			checks := now.Sub(lastCheck) >= 250*time.Millisecond
			if checks {
				lastCheck = now
			}
			stalled := progress.stalled()
			if stalled && idle < startupIdleTimeout {
				rt.Fatalf("stalled %v after the log last grew", idle)
			}
			if checks && !stalled && idle >= startupIdleTimeout+250*time.Millisecond+maxStep {
				rt.Fatalf("not stalled %v after the log last grew", idle)
			}
		}
	})
}

// A service manager reports only an exit status. A refusal is final, so the
// CLI shows what the daemon logged for this start: not an earlier start's
// lines, and not without the lines a fast refusal wrote before the start
// command returned and the wait began.
func TestServiceRefusalCarriesThisStartsLog(t *testing.T) {
	home := t.TempDir()
	log := filepath.Join(home, "daemon.log")
	if err := os.WriteFile(log, []byte("an earlier start\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	mark := MarkLogStart(home)
	// The daemon refuses and exits while the start command is still running.
	refusal := "This home was upgraded by a newer albedo (future); update albedo or restore a backup."
	root, err := os.OpenRoot(home)
	if err != nil {
		t.Fatal(err)
	}
	file, err := root.OpenFile("daemon.log", os.O_APPEND|os.O_WRONLY, 0o600)
	_ = root.Close()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteString(refusal + "\n"); err != nil {
		t.Fatal(err)
	}
	_ = file.Close()
	// Only now does the wait begin.
	progress := watchStartupFrom(home, mark)
	// stalled() advances its own size; the refusal keeps the start's offset.
	progress.stalled()

	err = progress.refusal(loginservice.ExitNewerStorage, home)
	var local *LocalError
	if !errors.As(err, &local) || local.Kind != StartupFailed {
		t.Fatalf("refusal: %v", err)
	}
	if !strings.Contains(err.Error(), refusal) || strings.Contains(err.Error(), "an earlier start") {
		t.Fatalf("refusal does not carry exactly this start's log: %v", err)
	}
	if progress.refusal(1, home) != nil {
		t.Fatal("an ordinary failure was reported as a refusal")
	}
}

// A launcher waiting for a daemon reports Gleam's packages as it compiles them,
// counted, then the daemon's startup phases in plain words, from this start's
// lines only, a line written in two parts read once it is whole.
func TestStartupReportsWhatTheDaemonLogs(t *testing.T) {
	home := t.TempDir()
	log := filepath.Join(home, "daemon.log")
	if err := os.WriteFile(log, []byte("  Compiling an_earlier_start\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	mark := MarkLogStart(home)
	var seen []StartupStatus
	ctx := WithStartupStatus(t.Context(), func(s StartupStatus) { seen = append(seen, s) })
	progress := watchStartupFrom(home, mark)
	progress.reportTo(ctx)
	root, err := os.OpenRoot(home)
	if err != nil {
		t.Fatal(err)
	}
	file, err := root.OpenFile("daemon.log", os.O_APPEND|os.O_WRONLY, 0o600)
	_ = root.Close()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = file.Close() }()
	now := time.Unix(1_000_000, 0)
	progress.now = func() time.Time { return now }
	write := func(text string) {
		if _, err := file.WriteString(text); err != nil {
			t.Fatal(err)
		}
		now = now.Add(time.Second)
		progress.stalled()
	}
	write("  Compiling gleam_stdlib\n\x1b[32m  Compiling\x1b[0m albedo_ext_web_sea")
	write("rch\n   Compiled in 24.07s\n    Running albedo.main\n")
	write("startup: opening storage and installing extensions\n")
	write("startup: migrating sessions\nsome other line\n")
	write("startup: starting services\n")
	want := []StartupStatus{
		{Compiling: "gleam_stdlib", Compiled: 1},
		{Compiling: "albedo_ext_web_search", Compiled: 2},
		{Compiling: "albedo_ext_web_search", Compiled: 2, Phase: "opening storage"},
		{Compiling: "albedo_ext_web_search", Compiled: 2, Phase: "migrating sessions"},
		{Compiling: "albedo_ext_web_search", Compiled: 2, Phase: "starting services"},
	}
	if fmt.Sprint(seen) != fmt.Sprint(want) {
		t.Fatalf("reported\n%v\nwant\n%v", seen, want)
	}
}
