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
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/testutil"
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
	testutil.WriteExecutable(t, manager, script)
	t.Setenv("ALBEDO_SYSTEMCTL", manager)
	launcher := filepath.Join(t.TempDir(), "daemon")
	testutil.WriteExecutable(t, launcher, "#!/bin/sh\nexit 42\n")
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
		{"missing capability", strings.Replace(readyServer, `"session_replay":2`, `"session_replay":0`, 1), daemon.ProtocolVersion},
		{"other protocol", strings.Replace(readyServer, `"protocol":5`, `"protocol":6`, 1), 6},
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

type serviceView struct {
	observation loginservice.Observation
	found       Discovery
}

type serviceChange struct {
	name  string
	apply func(*serviceView)
}

// managedView is a service view that a manager calls managed: an owned,
// loaded registration whose process is the daemon discovery authenticated.
func managedView(launchd bool) serviceView {
	program := loginservice.Definition{Executable: "/opt/albedo/bin/albedo", Environment: map[string]string{"PATH": "/bin"}}
	view := serviceView{
		observation: loginservice.Observation{File: loginservice.OwnedFile, Available: true, Definition: program},
		found:       Discovery{Kind: Running, Server: daemon.ServerInfo{Pid: 22, InstanceID: "current"}, Snapshot: daemon.ConnectionSnapshot{Pid: 22, InstanceID: "current"}},
	}
	if launchd {
		view.observation.Launchd = &loginservice.LaunchdObservation{Loaded: true, State: "running", PID: 22, Definition: program}
	} else {
		view.observation.Properties = map[string]string{"LoadState": "loaded", "ActiveState": "active", "SubState": "running", "MainPID": "22", "InvocationID": "f00d", "NeedDaemonReload": "no", "Job": ""}
	}
	return view
}

// serviceChanges are the single facts a manager or discovery may report
// otherwise, each in the forms the systemd property reader and the launchd
// print parser produce.
func serviceChanges(launchd bool) []serviceChange {
	other := loginservice.Definition{Executable: "/old/albedo", Environment: map[string]string{"PATH": "/bin"}}
	var changes []serviceChange
	add := func(name string, apply func(*serviceView)) { changes = append(changes, serviceChange{name, apply}) }
	for _, kind := range []DiscoveryKind{Absent, Stopping} {
		add(fmt.Sprintf("discovery %d", kind), func(v *serviceView) { v.found.Kind = kind })
	}
	for _, pid := range []int{0, 33} {
		add(fmt.Sprintf("server pid %d", pid), func(v *serviceView) { v.found.Server.Pid = pid })
		add(fmt.Sprintf("record pid %d", pid), func(v *serviceView) { v.found.Snapshot.Pid = pid })
	}
	for _, id := range []string{"", "older"} {
		add("server instance "+id, func(v *serviceView) { v.found.Server.InstanceID = id })
		add("record instance "+id, func(v *serviceView) { v.found.Snapshot.InstanceID = id })
	}
	for _, file := range []loginservice.ServiceFileKind{loginservice.AbsentFile, loginservice.ForeignFile, loginservice.DeclaredFile} {
		add("file "+string(file), func(v *serviceView) { v.observation.File = file })
	}
	add("problem", func(v *serviceView) { v.observation.Problem = "symlinked unit" })
	add("manager unavailable", func(v *serviceView) { v.observation.Available = false })
	if launchd {
		add("unloaded", func(v *serviceView) { v.observation.Launchd.Loaded = false })
		for _, state := range []string{"not running", "spawn scheduled", "xpcproxy", "SIGTERMed", "exited"} {
			add("state "+state, func(v *serviceView) { v.observation.Launchd.State = state })
		}
		for _, pid := range []int{0, 33} {
			add(fmt.Sprintf("job pid %d", pid), func(v *serviceView) { v.observation.Launchd.PID = pid })
		}
		for _, code := range []int{0, 75} {
			add(fmt.Sprintf("exit %d", code), func(v *serviceView) { v.observation.Launchd.ExitCode = &code })
		}
		add("loaded definition differs", func(v *serviceView) { v.observation.Launchd.Definition = other })
		return changes
	}
	for key, values := range map[string][]string{
		"LoadState":        {"not-found", "masked"},
		"ActiveState":      {"inactive", "failed", "activating", "deactivating", "reloading"},
		"SubState":         {"dead", "auto-restart"},
		"MainPID":          {"0", "33", ""},
		"InvocationID":     {""},
		"NeedDaemonReload": {"yes", ""},
		"Job":              {"42"},
	} {
		for _, value := range values {
			add(key+"="+value, func(v *serviceView) { v.observation.Properties[key] = value })
		}
	}
	add("loaded definition differs", func(v *serviceView) { v.observation.LoadedDefinition = other })
	return changes
}

// TestServiceClassesGrantOnlyWhatTheObservationProves is the Linux-run model
// of both managers' classification, which every daemon lifecycle command acts
// on (robot-docs/operations.md). Two verdicts grant authority: standalone lets
// the CLI launch a daemon directly, and managed lets it stop or restart the
// service's process. Standalone requires that no file, registration, or
// problem exists, so an unreadable, foreign, or still-registered service never
// falls back to a direct launch. Managed requires an owned or declared, loaded
// registration whose process is the daemon discovery authenticated, so an
// uncertain observation allows only attachment. Every combination of up to
// three changed facts from a managed view is checked, for both managers.
func TestServiceClassesGrantOnlyWhatTheObservationProves(t *testing.T) {
	checked := 0
	for _, launchd := range []bool{false, true} {
		changes := serviceChanges(launchd)
		var visit func(start int, applied []serviceChange)
		visit = func(start int, applied []serviceChange) {
			view := managedView(launchd)
			for _, change := range applied {
				change.apply(&view)
			}
			checkServiceClass(t, view.observation, view.found, applied)
			checked++
			if len(applied) == 3 {
				return
			}
			for i := start; i < len(changes); i++ {
				visit(i+1, append(slices.Clone(applied), changes[i]))
			}
		}
		visit(0, nil)
	}
	if checked < 1000 {
		t.Fatalf("checked only %d views", checked)
	}
}

func checkServiceClass(t *testing.T, observation loginservice.Observation, found Discovery, applied []serviceChange) {
	t.Helper()
	fail := func(format string, args ...any) {
		t.Helper()
		names := make([]string, len(applied))
		for i, change := range applied {
			names[i] = change.name
		}
		t.Fatalf("after %v: "+format, append([]any{names}, args...)...)
	}
	class := ClassifyService(observation, found)
	job, p := observation.Launchd, observation.Properties
	registered := job != nil && job.Loaded || job == nil && observation.Available && p["LoadState"] != "not-found"
	if class == NoService && (observation.File != loginservice.AbsentFile || observation.Problem != "" || registered) {
		fail("standalone granted beside file %s, problem %q, registered %v", observation.File, observation.Problem, registered)
	}
	if class != ManagedService {
		return
	}
	owned := observation.File == loginservice.OwnedFile || observation.File == loginservice.DeclaredFile
	authenticated := found.Kind == Running && found.Server.Pid > 0 && found.Server.Pid == found.Snapshot.Pid
	if !owned || observation.Problem != "" || !authenticated {
		fail("managed granted: file %s, problem %q, discovery %+v", observation.File, observation.Problem, found)
	}
	if job != nil {
		sameInstance := found.Snapshot.InstanceID != "" && found.Snapshot.InstanceID == found.Server.InstanceID
		if !job.Loaded || job.State != "running" || job.PID != found.Server.Pid || !sameInstance {
			fail("managed granted for launchd job %+v and discovery %+v", job, found)
		}
		return
	}
	drifted := observation.LoadedDefinition.Executable != "" && !SameServiceDefinition(observation.Definition, observation.LoadedDefinition)
	if p["LoadState"] != "loaded" || p["ActiveState"] != "active" || p["MainPID"] != strconv.Itoa(found.Server.Pid) || p["InvocationID"] == "" || p["NeedDaemonReload"] != "no" || p["Job"] != "" || drifted {
		fail("managed granted for unit %v (drifted %v) and discovery %+v", p, drifted, found)
	}
}

// Timing-dependent retry and holder precedence cannot be reliably forced through
// a healthy daemon. These cases prevent kickstarting retries or stopping a holder.

func TestLaunchdHolderAndRetryPrecedence(t *testing.T) {
	failure := 75
	for _, test := range []struct {
		exit        *int
		name, state string
		reason      string
		want        ServiceClass
		found       Discovery
		pid         int
	}{
		{name: "retry gap", state: "not running", exit: &failure, want: ServiceRetrying},
		{name: "retry gap after an OS kill", state: "not running", reason: "OS_REASON_CODESIGNING", want: ServiceRetrying},
		{name: "healthy recovery overrides prior failure", state: "running", pid: 22, exit: &failure, found: Discovery{Kind: Running, Server: daemon.ServerInfo{Pid: 22, InstanceID: "current"}, Snapshot: daemon.ConnectionSnapshot{Pid: 22, InstanceID: "current"}}, want: ManagedService},
		{name: "spawning job with a matching daemon is not yet managed", state: "xpcproxy", pid: 22, found: Discovery{Kind: Running, Server: daemon.ServerInfo{Pid: 22, InstanceID: "current"}, Snapshot: daemon.ConnectionSnapshot{Pid: 22, InstanceID: "current"}}, want: ServiceTransition},
		{name: "missing authenticated pid", state: "running", pid: 22, found: Discovery{Kind: Running, Snapshot: daemon.ConnectionSnapshot{Pid: 22, InstanceID: "current"}}, want: UnsafeService},
	} {
		t.Run(test.name, func(t *testing.T) {
			observation := loginservice.Observation{File: loginservice.OwnedFile, Available: true, Launchd: &loginservice.LaunchdObservation{Loaded: true, State: test.state, PID: test.pid, ExitCode: test.exit, OSReason: test.reason}}
			if got := ClassifyService(observation, test.found); got != test.want {
				t.Fatalf("got %s, want %s", got, test.want)
			}
		})
	}
}

func TestLaunchdDeclarationControlPreservesHolderAndStop(t *testing.T) {
	found := Discovery{Kind: Running, Server: daemon.ServerInfo{Pid: 22, InstanceID: "current"}, Snapshot: daemon.ConnectionSnapshot{Pid: 22, InstanceID: "current"}}
	loaded := loginservice.Definition{Executable: "/opt/albedo/bin/albedo", Environment: map[string]string{"PATH": "/bin"}}
	observation := loginservice.Observation{File: loginservice.DeclaredFile, Definition: loaded, Launchd: &loginservice.LaunchdObservation{Loaded: true, State: "running", PID: 22, Definition: loaded, Disabled: true}}
	if got := ClassifyService(observation, found); got != ManagedService {
		t.Fatalf("disabled authenticated daemon: %s", got)
	}
	view := ServiceView{Class: ManagedService, Observation: observation}
	if view.LaunchdStartError() == nil {
		t.Fatal("disabled declaration allowed start")
	}
	observation.Launchd.PID = 33
	if got := ClassifyService(observation, found); got != StandaloneBeside {
		t.Fatalf("independent holder: %s", got)
	}
	observation.Launchd.Loaded = false
	if got := ClassifyService(observation, found); got != UnsafeService {
		t.Fatalf("unloaded declaration granted holder lifecycle: %s", got)
	}
}
