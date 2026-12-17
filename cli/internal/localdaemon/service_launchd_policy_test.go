// Timing-dependent retry and holder precedence cannot be reliably forced through
// a healthy daemon. These cases prevent kickstarting retries or stopping a holder.
package localdaemon

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/loginservice"
)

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
