package localdaemon

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/loginservice"
)

type ServiceClass string

const (
	NoService         ServiceClass = "standalone"
	ServiceRetrying   ServiceClass = "retrying"
	ServiceIdle       ServiceClass = "idle"
	ManagedService    ServiceClass = "managed"
	StandaloneBeside  ServiceClass = "standalone_beside_service"
	ServiceTransition ServiceClass = "transitioning"
	UnsafeService     ServiceClass = "unsupported"
	UnloadedService   ServiceClass = "unloaded"
	UnknownService    ServiceClass = "manager_unavailable"
)

type ServiceView struct {
	Unit        loginservice.DaemonUnit
	Observation loginservice.Observation
	Class       ServiceClass
	Problem     string
	Discovery   Discovery
}

func ClassifyService(observation loginservice.Observation, found Discovery) ServiceClass {
	if observation.Launchd != nil {
		return classifyLaunchd(observation, found)
	}
	p := observation.Properties
	if observation.Problem == "" && observation.File == loginservice.AbsentFile && (!observation.Available || p["LoadState"] == "not-found") {
		return NoService
	}
	if (observation.File != loginservice.OwnedFile && observation.File != loginservice.DeclaredFile) || observation.Problem != "" || p["LoadState"] != "loaded" {
		if observation.File == loginservice.OwnedFile && observation.Problem == "" && p["LoadState"] == "not-found" {
			return UnloadedService
		}
		return UnsafeService
	}
	if p["NeedDaemonReload"] != "no" || (observation.LoadedDefinition.Executable != "" && !SameServiceDefinition(observation.Definition, observation.LoadedDefinition)) {
		return UnsafeService
	}
	if found.Kind == Stopping || p["ActiveState"] == "activating" || p["ActiveState"] == "deactivating" || p["ActiveState"] == "reloading" || strings.HasPrefix(p["SubState"], "auto-restart") || p["Job"] != "" {
		return ServiceTransition
	}
	if found.Kind == Running && found.Server.Pid == 0 {
		return UnsafeService
	}
	pid, err := strconv.Atoi(p["MainPID"])
	if err != nil {
		return UnsafeService
	}
	if (p["ActiveState"] == "inactive" || p["ActiveState"] == "failed") && pid == 0 {
		if found.Kind == Running {
			return StandaloneBeside
		}
		return ServiceIdle
	}
	if p["ActiveState"] == "active" && found.Kind == Running && found.Server.Pid > 0 && pid == found.Server.Pid && pid == found.Snapshot.Pid {
		if p["InvocationID"] == "" {
			return UnsafeService
		}
		return ManagedService
	}
	if p["ActiveState"] == "active" && found.Kind != Running {
		return ServiceTransition
	}
	return UnsafeService
}

func ObserveService(ctx context.Context, home string) (ServiceView, error) {
	var unit loginservice.DaemonUnit
	var before loginservice.Observation
	var managerErr error
	if runtime.GOOS == "linux" || runtime.GOOS == "darwin" {
		unit, before, managerErr = loginservice.FindDaemon(ctx, home)
	}
	found, err := Discover(ctx, home)
	var compatibility *daemon.CompatibilityError
	if err != nil && (!errors.As(err, &compatibility) || found.Kind != Running) {
		return ServiceView{Unit: unit, Observation: before, Discovery: found}, err
	}
	view := ServiceView{Unit: unit, Observation: before, Discovery: found}
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		view.Class = NoService
		return view, nil
	}
	if managerErr != nil {
		view.Class = UnknownService
		view.Problem = managerErr.Error()
		return view, nil
	}
	if runtime.GOOS == "darwin" {
		return observeLaunchdIdentity(ctx, home, view)
	}
	view.Class = ClassifyService(before, found)
	view.Problem = before.Problem
	if before.Problem == "" && before.LoadedDefinition.Executable != "" && !SameServiceDefinition(before.Definition, before.LoadedDefinition) {
		view.Problem = "loaded service definition differs from file; " + ServiceAdvice(before)
	}
	if before.Problem == "" && before.Properties["NeedDaemonReload"] == "yes" {
		view.Problem = "unit needs daemon-reload; " + ServiceAdvice(before)
	}
	if before.File == loginservice.DeclaredFile || view.Class == ManagedService {
		after, err := unit.Observe(ctx)
		if err != nil {
			view.Class = UnknownService
			view.Problem = err.Error()
		} else if !RevalidateDeclaration(unit, before, after) {
			view.Class = UnsafeService
			view.Problem = "service declaration changed while checking daemon identity"
		} else if view.Class == ManagedService && (after.Properties["MainPID"] != before.Properties["MainPID"] || after.Properties["InvocationID"] != before.Properties["InvocationID"] || ClassifyService(after, found) != ManagedService) {
			view.Class = ServiceTransition
			view.Problem = "service changed while checking daemon identity"
		} else if before.File == loginservice.DeclaredFile {
			// The manager may have started an idle declaration during discovery.
			// Use its latest eligibility instead of submitting a redundant start.
			view.Class = ClassifyService(after, found)
			view.Observation = after
		}
	}
	return view, nil
}

func (view ServiceView) MutationError() error {
	reason := view.Problem
	if reason == "" {
		reason = "service registration or process does not match this daemon"
	}
	return fmt.Errorf("%s: %s (%s); inspect with albedo daemon status", view.Unit.Name(), reason, view.Class)
}

type ServicePolicyChanged struct{}

func (*ServicePolicyChanged) Error() string {
	return "daemon service registration changed during launch"
}

func checkDirectLaunch(ctx context.Context, home string) error {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		return nil
	}
	_, observation, err := loginservice.FindDaemon(ctx, home)
	if err != nil || ClassifyService(observation, Discovery{}) != NoService {
		return &ServicePolicyChanged{}
	}
	return nil
}

func LockLauncher(ctx context.Context, home string) (*os.File, error) {
	return acquireLauncher(ctx, home)
}

func AwaitManaged(ctx context.Context, home string, dead daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	return awaitManaged(ctx, home, dead, nil)
}

func AwaitManagedService(ctx context.Context, home string, initial ServiceView) (*daemon.Connection, error) {
	return awaitManaged(ctx, home, initial.Discovery.Snapshot, &initial)
}

func awaitManaged(ctx context.Context, home string, dead daemon.ConnectionSnapshot, initial *ServiceView) (*daemon.Connection, error) {
	progress := watchStartup(home)
	for {
		view, err := ObserveService(ctx, home)
		if err != nil {
			var local *LocalError
			if dead.Pid == 0 || view.Discovery.Snapshot != dead || !errors.As(err, &local) || (local.Kind != InvalidDiscovery && local.Kind != AuthenticationFailed) {
				return nil, err
			}
			view.Class = ServiceTransition
		}
		if initial != nil && !RevalidateDeclaration(initial.Unit, initial.Observation, view.Observation) {
			return nil, errors.New("service declaration changed during startup; replacement left untouched")
		}
		if view.Class == ManagedService {
			return daemon.Attach(ctx, view.Discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, home) })
		}
		p := view.Observation.Properties
		if p["ActiveState"] == "failed" {
			return nil, fmt.Errorf("daemon service failed: result=%s status=%s; check %s/daemon.log", p["Result"], p["ExecMainStatus"], home)
		}
		if view.Class == ServiceIdle && p["ActiveState"] == "inactive" {
			return nil, fmt.Errorf("daemon service exited before becoming ready; check %s/daemon.log", home)
		}
		if view.Class != ServiceTransition && view.Class != ServiceIdle {
			return nil, view.MutationError()
		}
		if progress.stalled() {
			return nil, fmt.Errorf("daemon service made no log progress; check %s/daemon.log", home)
		}
		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
		}
	}
}

type ServiceStatus struct {
	Unit    string       `json:"unit"`
	Class   ServiceClass `json:"class"`
	State   string       `json:"state"`
	Problem string       `json:"problem,omitempty"`
	Note    string       `json:"note,omitempty"`
	Manager string       `json:"manager,omitempty"`
	Pid     int          `json:"pid"`
	MainPID int          `json:"main_pid"`
}

// RevalidateDeclaration compares an external operation's original source and loaded
// contract with a later observation, then rereads the filesystem to catch replacements
// during the manager reply. Nondeclared originals only reject becoming declared;
// owned services retain their separate ownership checks.
func RevalidateDeclaration(unit loginservice.DaemonUnit, before, after loginservice.Observation) bool {
	if before.File != loginservice.DeclaredFile {
		return after.File != loginservice.DeclaredFile
	}
	if before.Problem != "" || after.Problem != "" || after.File != loginservice.DeclaredFile || !before.Snapshot.Same(after.Snapshot) || !unit.DeclarationUnchanged(before.Snapshot) || !SameServiceDefinition(before.Definition, after.Definition) {
		return false
	}
	if before.Launchd != nil {
		return after.Launchd != nil && before.Launchd.Loaded == after.Launchd.Loaded && SameServiceDefinition(before.Launchd.Definition, after.Launchd.Definition)
	}
	return SameServiceDefinition(before.LoadedDefinition, after.LoadedDefinition)
}

func ServiceAdvice(observation loginservice.Observation) string {
	if observation.File == loginservice.DeclaredFile {
		return "reconcile or remove through the declaration owner, such as Home Manager"
	}
	return "reconcile with albedo daemon install, or remove with albedo daemon uninstall"
}

func ServiceOwnershipNote(observation loginservice.Observation) string {
	if observation.File == loginservice.DeclaredFile {
		return "externally managed by its declaration owner, such as Home Manager"
	}
	return ""
}
