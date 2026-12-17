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
	"albedo/cli/internal/platform/loginservice"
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

func classifySystemdProcess(properties map[string]string, found Discovery) ServiceClass {
	if isSystemdTransitioning(properties, found) {
		return ServiceTransition
	}
	if found.Kind == Running && found.Server.Pid == 0 {
		return UnsafeService
	}
	pid, err := strconv.Atoi(properties["MainPID"])
	if err != nil {
		return UnsafeService
	}
	activeState := properties["ActiveState"]
	if (activeState == "inactive" || activeState == "failed") && pid == 0 {
		if found.Kind == Running {
			return StandaloneBeside
		}
		return ServiceIdle
	}
	if activeState == "active" && matchesRunningDaemon(pid, found) {
		if properties["InvocationID"] == "" {
			return UnsafeService
		}
		return ManagedService
	}
	if activeState == "active" && found.Kind != Running {
		return ServiceTransition
	}
	return UnsafeService
}

func isSystemdTransitioning(properties map[string]string, found Discovery) bool {
	if found.Kind == Stopping || properties["Job"] != "" {
		return true
	}
	switch properties["ActiveState"] {
	case "activating", "deactivating", "reloading":
		return true
	}
	return strings.HasPrefix(properties["SubState"], "auto-restart")
}

func matchesRunningDaemon(pid int, found Discovery) bool {
	return found.Kind == Running && found.Server.Pid > 0 && pid == found.Server.Pid && pid == found.Snapshot.Pid
}

func isManagedServicePlatform() bool {
	return runtime.GOOS == "linux" || runtime.GOOS == "darwin"
}

func ObserveService(ctx context.Context, home string) (ServiceView, error) {
	var unit loginservice.DaemonUnit
	var before loginservice.Observation
	var managerErr error
	if isManagedServicePlatform() {
		unit, before, managerErr = loginservice.FindDaemon(ctx, home)
	}
	found, err := Discover(ctx, home)
	var compatibility *daemon.CompatibilityError
	if err != nil && (!errors.As(err, &compatibility) || found.Kind != Running) {
		return ServiceView{Unit: unit, Observation: before, Discovery: found}, err
	}
	view := ServiceView{Unit: unit, Observation: before, Discovery: found}
	return classifyServiceView(ctx, home, view, managerErr), nil
}

func classifyServiceView(ctx context.Context, home string, view ServiceView, managerErr error) ServiceView {
	if !isManagedServicePlatform() {
		view.Class = NoService
		return view
	}
	if managerErr != nil {
		view.Class = UnknownService
		view.Problem = managerErr.Error()
		return view
	}
	if loginservice.UsesLaunchd() {
		return observeLaunchdIdentity(ctx, home, view)
	}
	return observeSystemdIdentity(ctx, view)
}

func observeSystemdIdentity(ctx context.Context, view ServiceView) ServiceView {
	before := view.Observation
	view.Class = ClassifyService(before, view.Discovery)
	view.Problem = systemdObservationProblem(before)
	if view.Class != ManagedService {
		return view
	}
	after, err := view.Unit.Observe(ctx)
	if err != nil {
		view.Class = UnknownService
		view.Problem = err.Error()
		return view
	}
	if !systemdIdentityUnchanged(before, after, view.Discovery) {
		view.Class = ServiceTransition
		view.Problem = "service changed while checking daemon identity"
	}
	return view
}

func systemdObservationProblem(observation loginservice.Observation) string {
	if observation.Problem != "" {
		return observation.Problem
	}
	problem := ""
	if observation.LoadedDefinition.Executable != "" && !SameServiceDefinition(observation.Definition, observation.LoadedDefinition) {
		problem = "loaded service definition differs from file; " + ServiceAdvice(observation)
	}
	if observation.Properties["NeedDaemonReload"] == "yes" {
		problem = "unit needs daemon-reload; " + ServiceAdvice(observation)
	}
	return problem
}

func systemdIdentityUnchanged(before, after loginservice.Observation, found Discovery) bool {
	return after.Properties["MainPID"] == before.Properties["MainPID"] &&
		after.Properties["InvocationID"] == before.Properties["InvocationID"] &&
		ClassifyService(after, found) == ManagedService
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
			if !isStaleManagedDiscoveryError(err, view, dead) {
				return nil, err
			}
			view.Class = ServiceTransition
		}
		if view.Class == ManagedService {
			return daemon.Attach(ctx, view.Discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, home) })
		}
		if err := checkManagedStartupState(view, home, &progress); err != nil {
			return nil, err
		}
		if err := waitServicePoll(ctx); err != nil {
			return nil, err
		}
	}
}

func isStaleManagedDiscoveryError(err error, view ServiceView, dead daemon.ConnectionSnapshot) bool {
	var local *LocalError
	if dead.Pid == 0 || view.Discovery.Snapshot != dead || !errors.As(err, &local) {
		return false
	}
	return local.Kind == InvalidDiscovery || local.Kind == AuthenticationFailed
}

func checkManagedStartupState(view ServiceView, home string, progress *startupProgress) error {
	properties := view.Observation.Properties
	if properties["ActiveState"] == "failed" {
		return managedFailureError(properties, home, progress)
	}
	if view.Class == ServiceIdle && properties["ActiveState"] == "inactive" {
		return fmt.Errorf("daemon service exited before becoming ready; check %s/daemon.log", home)
	}
	if view.Class != ServiceTransition && view.Class != ServiceIdle {
		return view.MutationError()
	}
	if progress.stalled() {
		return fmt.Errorf("daemon service made no log progress; check %s/daemon.log", home)
	}
	return nil
}

func managedFailureError(properties map[string]string, home string, progress *startupProgress) error {
	// The unit's RestartPreventExitStatus leaves a refusal failed.
	if status, err := strconv.Atoi(properties["ExecMainStatus"]); err == nil {
		if refused := progress.refusal(status, home); refused != nil {
			return refused
		}
	}
	return fmt.Errorf("daemon service failed: result=%s status=%s; check %s/daemon.log", properties["Result"], properties["ExecMainStatus"], home)
}

func waitServicePoll(ctx context.Context) error {
	timer := time.NewTimer(100 * time.Millisecond)
	select {
	case <-ctx.Done():
		timer.Stop()
		return ctx.Err()
	case <-timer.C:
		return nil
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
