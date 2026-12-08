// Service policy errors and partial manager observations cannot be arranged
// reliably through a healthy daemon; these values drive the launch decision.
package localdaemon

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/loginservice"
)

func TestServicePolicyDoesNotTurnUncertaintyIntoDirectLaunch(t *testing.T) {
	for _, test := range []struct {
		name                            string
		file                            loginservice.ServiceFileKind
		load, active, sub, pid, problem string
		want                            ServiceClass
		found                           Discovery
	}{
		{name: "no registration", file: "absent", load: "not-found", want: NoService},
		{name: "registered elsewhere", file: "absent", load: "loaded", want: UnsafeService},
		{name: "foreign link", file: "foreign", load: "not-found", want: UnsafeService},
		{name: "unloaded", file: "owned", load: "not-found", want: UnloadedService},
		{name: "invalid main pid", file: "owned", load: "loaded", active: "active", pid: "invalid", want: UnsafeService},
		{name: "idle", file: "owned", load: "loaded", active: "inactive", pid: "0", want: ServiceIdle},
		{name: "waiting restart", file: "owned", load: "loaded", active: "activating", sub: "auto-restart", pid: "0", want: ServiceTransition},
		{name: "unsupported contract", file: "owned", load: "loaded", problem: "KillMode", want: UnsafeService},
		{name: "managed", file: "owned", load: "loaded", active: "active", pid: "123", found: Discovery{Kind: Running, Snapshot: daemon.ConnectionSnapshot{Pid: 123}, Server: daemon.ServerInfo{Pid: 123}}, want: ManagedService},
		{name: "legacy beside inactive registration", file: "owned", load: "loaded", active: "inactive", pid: "0", found: Discovery{Kind: Running, Snapshot: daemon.ConnectionSnapshot{Pid: 123}}, want: UnsafeService},
		{name: "legacy identity", file: "owned", load: "loaded", active: "active", pid: "123", found: Discovery{Kind: Running, Snapshot: daemon.ConnectionSnapshot{Pid: 123}}, want: UnsafeService},
		{name: "other main pid", file: "owned", load: "loaded", active: "active", pid: "124", found: Discovery{Kind: Running, Snapshot: daemon.ConnectionSnapshot{Pid: 123}, Server: daemon.ServerInfo{Pid: 123}}, want: UnsafeService},
	} {
		t.Run(test.name, func(t *testing.T) {
			observation := loginservice.Observation{File: test.file, Problem: test.problem, Available: true, Properties: map[string]string{"LoadState": test.load, "ActiveState": test.active, "SubState": test.sub, "MainPID": test.pid, "NeedDaemonReload": "no", "InvocationID": "current"}}
			if got := ClassifyService(observation, test.found); got != test.want {
				t.Fatalf("got %s, want %s", got, test.want)
			}
		})
	}
}

func TestRegistrationIsRecheckedAfterLauncherLock(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("systemd policy is Linux-only")
	}
	home := t.TempDir()
	manager := filepath.Join(t.TempDir(), "manager")
	registration := filepath.Join(t.TempDir(), "registered")
	script := "#!/bin/sh\nif [ -f '" + registration + "' ]; then echo LoadState=loaded; else echo LoadState=not-found; fi\n"
	if err := os.WriteFile(manager, []byte(script), 0o700); err != nil { //nolint:gosec // G306: executable test stub script
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_SYSTEMCTL", manager)
	launcher := filepath.Join(t.TempDir(), "daemon")
	if err := os.WriteFile(launcher, []byte("#!/bin/sh\nexit 42\n"), 0o700); err != nil { //nolint:gosec // G306: executable test stub script
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_DAEMON", launcher)
	view, err := ObserveService(t.Context(), home)
	if err != nil || view.Class != NoService {
		t.Fatalf("initial policy: %+v %v", view, err)
	}
	lock, err := LockLauncher(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lock.Close() }()
	finished := make(chan error, 1)
	go func() { _, launchErr := Launch(t.Context(), LocalOptions{HomeDir: home}); finished <- launchErr }()
	if err = os.WriteFile(registration, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	_ = lock.Close()
	select {
	case err := <-finished:
		if _, changed := errors.AsType[*ServicePolicyChangedError](err); !changed {
			t.Fatalf("waiter did not return to service policy: %v", err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("launcher did not resume")
	}
}

func TestServiceObservationLeavesCompatibilityDecisionsToConnector(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	t.Setenv("ALBEDO_SYSTEMCTL", filepath.Join(t.TempDir(), "no-manager"))
	for _, test := range []struct {
		name, response string
		protocol       int
	}{
		{"missing capability", strings.Replace(readyServer, `"session_replay":2`, `"session_replay":0`, 1), 4},
		{"other protocol", strings.Replace(readyServer, `"protocol":4`, `"protocol":5`, 1), 5},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = fmt.Fprint(w, test.response) }))
			defer server.Close()
			home := t.TempDir()
			writeDiscovery(t, home, daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Pid: os.Getpid(), Token: "token", Version: test.protocol, Build: "verified-build"})
			view, err := ObserveService(t.Context(), home)
			if err != nil || view.Class != NoService || view.Discovery.Kind != Running {
				t.Fatalf("live incompatible daemon was hidden from connector: %+v %v", view, err)
			}
			if _, compatible := errors.AsType[*daemon.CompatibilityError](daemon.CheckCompatible(view.Discovery.Server)); !compatible {
				t.Fatal("compatibility failure was lost")
			}
		})
	}
}
