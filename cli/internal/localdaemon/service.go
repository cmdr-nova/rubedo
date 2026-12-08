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
	if class, decided := classifySystemdUnitState(observation); decided {
		return class
	}
	return classifySystemdProcess(observation.Properties, found)
}

func classifySystemdUnitState(observation loginservice.Observation) (ServiceClass, bool) {
	p := observation.Properties
	if observation.Problem == "" && observation.File == loginservice.AbsentFile && (!observation.Available || p["LoadState"] == "not-found") {
		return NoService, true
	}
	if (observation.File != loginservice.OwnedFile && observation.File != loginservice.DeclaredFile) || observation.Problem != "" || p["LoadState"] != "loaded" {
		if observation.File == loginservice.OwnedFile && observation.Problem == "" && p["LoadState"] == "not-found" {
			return UnloadedService, true
		}
		return UnsafeService, true
	}
	if p["NeedDaemonReload"] != "no" || (observation.LoadedDefinition.Executable != "" && !SameServiceDefinition(observation.Definition, observation.LoadedDefinition)) {
		return UnsafeService, true
	}
	return "", false
}

func classifySystemdProcess(p map[string]string, found Discovery) ServiceClass {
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
		return view, nil //nolint:nilerr // manager unavailability is reported via ServiceView.Class and Problem
	}
	if loginservice.UsesLaunchd() {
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
	if view.Class == ManagedService {
		after, err := unit.Observe(ctx)
		if err != nil {
			view.Class = UnknownService
			view.Problem = err.Error()
		} else if after.Properties["MainPID"] != before.Properties["MainPID"] || after.Properties["InvocationID"] != before.Properties["InvocationID"] || ClassifyService(after, found) != ManagedService {
			view.Class = ServiceTransition
			view.Problem = "service changed while checking daemon identity"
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

type ServicePolicyChangedError struct{}

func (*ServicePolicyChangedError) Error() string {
	return "daemon service registration changed during launch"
}

func checkDirectLaunch(ctx context.Context, home string) error {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		return nil
	}
	_, observation, err := loginservice.FindDaemon(ctx, home)
	if err != nil {
		// A caller that gave up during the check hears that, not a change.
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		return &ServicePolicyChangedError{}
	}
	if ClassifyService(observation, Discovery{}) != NoService {
		return &ServicePolicyChangedError{}
	}
	return nil
}

func LockLauncher(ctx context.Context, home string) (*os.File, error) {
	return acquireLauncher(ctx, home)
}

// AwaitManaged waits for the service's daemon. mark is where this start's
// log begins, taken before the start was submitted.
func AwaitManaged(ctx context.Context, home string, dead daemon.ConnectionSnapshot, mark LogStart) (*daemon.Connection, error) {
	progress := watchStartupFrom(home, mark)
	for {
		view, err := ObserveService(ctx, home)
		if err != nil {
			var local *LocalError
			if dead.Pid == 0 || view.Discovery.Snapshot != dead || !errors.As(err, &local) || (local.Kind != InvalidDiscovery && local.Kind != AuthenticationFailed) {
				return nil, err
			}
			view.Class = ServiceTransition
		}
		if view.Class == ManagedService {
			return daemon.Attach(ctx, view.Discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, home) })
		}
		p := view.Observation.Properties
		if p["ActiveState"] == "failed" {
			// The unit's RestartPreventExitStatus leaves a refusal failed.
			if status, err := strconv.Atoi(p["ExecMainStatus"]); err == nil {
				if refused := progress.refusal(status, home); refused != nil {
					return nil, refused
				}
			}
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

func ServiceAdvice(observation loginservice.Observation) string {
	if observation.File == loginservice.DeclaredFile {
		return "reconcile or remove through the declaration owner, such as home-manager"
	}
	return "reconcile with albedo daemon install, or remove with albedo daemon uninstall"
}

func ServiceOwnershipNote(observation loginservice.Observation) string {
	if observation.File == loginservice.DeclaredFile {
		return "externally managed by its declaration owner, such as home-manager"
	}
	return ""
}
