package localdaemon

import (
	"fmt"
	"slices"
	"strconv"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/loginservice"
)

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
