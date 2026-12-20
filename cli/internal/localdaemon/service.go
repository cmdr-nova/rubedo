package localdaemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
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
	progress.reportTo(ctx)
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

func SameServiceDefinition(left, right loginservice.Definition) bool {
	return left.Executable == right.Executable && maps.Equal(left.Environment, right.Environment)
}

// LaunchdDrift reports an owned file whose loaded registration differs from it.
// A declarative unit's observation already carries the loaded definition.
func LaunchdDrift(observation loginservice.Observation) bool {
	return observation.File == loginservice.OwnedFile && observation.Launchd != nil && observation.Launchd.Loaded && !SameServiceDefinition(observation.Definition, observation.Launchd.Definition)
}

func classifyLaunchd(observation loginservice.Observation, found Discovery) ServiceClass {
	job := observation.Launchd
	if class, decided := classifyLaunchdFileState(observation, job); decided {
		return class
	}
	if class, decided := classifyLaunchdRunning(job, found); decided {
		return class
	}
	if !job.Loaded {
		return UnloadedService
	}
	if isLaunchdTransitioning(job, found) {
		return ServiceTransition
	}
	if job.State == "spawn scheduled" || launchdRunFailed(job) {
		return ServiceRetrying
	}
	if job.State == "not running" {
		return ServiceIdle
	}
	return UnsafeService
}

func classifyLaunchdFileState(observation loginservice.Observation, job *loginservice.LaunchdObservation) (ServiceClass, bool) {
	if observation.File == loginservice.AbsentFile && !job.Loaded && observation.Problem == "" {
		return NoService, true
	}
	if observation.Problem != "" || (observation.File != loginservice.OwnedFile && observation.File != loginservice.DeclaredFile) {
		return UnsafeService, true
	}
	if observation.File == loginservice.DeclaredFile && !job.Loaded {
		return UnsafeService, true
	}
	return "", false
}

func classifyLaunchdRunning(job *loginservice.LaunchdObservation, found Discovery) (ServiceClass, bool) {
	if found.Kind != Running {
		return "", false
	}
	if !hasVerifiedRunningDaemon(found) {
		return UnsafeService, true
	}
	if !job.Loaded || job.PID != found.Server.Pid {
		return StandaloneBeside, true
	}
	if job.State == "running" {
		return ManagedService, true
	}
	return "", false
}

func hasVerifiedRunningDaemon(found Discovery) bool {
	return found.Server.Pid > 0 &&
		found.Server.Pid == found.Snapshot.Pid &&
		found.Snapshot.InstanceID != "" &&
		found.Snapshot.InstanceID == found.Server.InstanceID
}

func isLaunchdTransitioning(job *loginservice.LaunchdObservation, found Discovery) bool {
	if found.Kind == Stopping {
		return true
	}
	switch job.State {
	case "SIGTERMed", "running", "xpcproxy":
		return true
	}
	return false
}

func observeLaunchdIdentity(ctx context.Context, home string, view ServiceView) ServiceView {
	view.Class = ClassifyService(view.Observation, view.Discovery)
	view.Problem = view.Observation.Problem
	if view.Class != ManagedService {
		return view
	}
	if !daemonRecordMatches(home, view.Discovery.Snapshot) {
		view.Class = ServiceTransition
		view.Problem = "daemon record changed while checking daemon identity"
		return view
	}
	after, err := view.Unit.Observe(ctx)
	if err != nil {
		view.Class = UnknownService
		view.Problem = err.Error()
		return view
	}
	if !launchdIdentityUnchanged(view.Observation, after, view.Discovery) {
		view.Class = ServiceTransition
		view.Problem = "service changed while checking daemon identity"
	}
	return view
}

func daemonRecordMatches(home string, found daemon.ConnectionSnapshot) bool {
	record, err := os.DirFS(filepath.Clean(home)).Open("daemon.json")
	if err != nil {
		return false
	}
	data, err := io.ReadAll(io.LimitReader(record, 64*1024+1))
	_ = record.Close()
	if err != nil || len(data) > 64*1024 {
		return false
	}
	var snapshot daemon.ConnectionSnapshot
	if json.Unmarshal(data, &snapshot) != nil {
		return false
	}
	// daemon.json carries no instance ID; discovery authenticated it through /server.
	return snapshot.Pid == found.Pid &&
		snapshot.Token == found.Token &&
		snapshot.Port == found.Port &&
		(snapshot.InstanceID == "" || snapshot.InstanceID == found.InstanceID)
}

func launchdIdentityUnchanged(before, after loginservice.Observation, found Discovery) bool {
	beforeJob, afterJob := before.Launchd, after.Launchd
	return afterJob != nil &&
		ClassifyService(after, found) == ManagedService &&
		beforeJob.Path == afterJob.Path &&
		beforeJob.PID == afterJob.PID &&
		beforeJob.Runs == afterJob.Runs &&
		SameServiceDefinition(beforeJob.Definition, afterJob.Definition)
}

// LaunchdStartError refuses a start the registration cannot safely make.
// A transient identity mismatch is a transition, not a refusal.
func (view ServiceView) LaunchdStartError() error {
	if view.Class == UnsafeService || view.Class == UnknownService {
		return view.MutationError()
	}
	if job := view.Observation.Launchd; job != nil && job.Disabled {
		return fmt.Errorf("service is disabled; Albedo leaves the override unchanged; to enable it, run launchctl enable %s", view.Unit.Target())
	}
	if LaunchdDrift(view.Observation) {
		return errors.New("loaded service differs from its file; run albedo daemon uninstall, then albedo daemon install")
	}
	return nil
}

// LaunchdSpawnTimeout bounds how long one spawn may stay in xpcproxy, the
// state between launchd's spawn and the exec of the job's program. An exec
// takes milliseconds. Tests shorten it.
var LaunchdSpawnTimeout = 10 * time.Second

// LaunchdSpawnStuckError reports a spawn that never reached exec. launchd keeps
// such a job until its registration is removed.
type LaunchdSpawnStuckError struct{ PID int }

func (stuck *LaunchdSpawnStuckError) Error() string {
	return fmt.Sprintf("service spawn stuck before exec (pid %d); run albedo daemon uninstall, then albedo daemon install", stuck.PID)
}

// AwaitLaunchd waits for a bracket-validated managed daemon. Failure is
// reported only once launchd has made an attempt after initial, so a reply
// that precedes the spawn is not mistaken for a stopped service; runs may
// also reset, which leaves the wait to the log-progress bound. mark is where
// this start's log begins, taken before any bootstrap or kickstart.
func AwaitLaunchd(ctx context.Context, home string, initial loginservice.Observation, submitted bool, mark LogStart) (*daemon.Connection, error) {
	progress := watchStartupFrom(home, mark)
	progress.reportTo(ctx)
	baseline := initial.Launchd
	if baseline != nil && !baseline.Loaded {
		baseline = nil
	}
	var initialRuns uint64
	if baseline != nil {
		initialRuns = baseline.Runs
	}
	spawnPID, spawnSeen := 0, time.Time{}
	for {
		view, err := ObserveService(ctx, home)
		if err != nil {
			return nil, err
		}
		if err = validateLaunchdStartupView(view, initial, baseline); err != nil {
			return nil, err
		}
		job := view.Observation.Launchd
		baseline = job
		if view.Class == ManagedService {
			return daemon.Attach(ctx, view.Discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, home) })
		}
		if spawnPID, spawnSeen, err = trackLaunchdSpawn(job, spawnPID, spawnSeen); err != nil {
			return nil, err
		}
		if err = checkLaunchdStartupFailure(view, initial, home, initialRuns, submitted, &progress); err != nil {
			return nil, err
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

func validateLaunchdStartupView(view ServiceView, initial loginservice.Observation, baseline *loginservice.LaunchdObservation) error {
	if err := view.LaunchdStartError(); err != nil {
		return err
	}
	job := view.Observation.Launchd
	if job == nil || !job.Loaded {
		return errors.New("service disappeared during startup; configuration left in place")
	}
	if (initial.File == loginservice.OwnedFile || initial.File == loginservice.DeclaredFile) && !SameServiceDefinition(initial.Definition, job.Definition) {
		return errors.New("loaded service definition changed during startup; file retained")
	}
	if baseline != nil && (baseline.Path != job.Path || !SameServiceDefinition(baseline.Definition, job.Definition)) {
		return errors.New("service definition changed during startup")
	}
	return nil
}

func trackLaunchdSpawn(job *loginservice.LaunchdObservation, spawnPID int, spawnSeen time.Time) (int, time.Time, error) {
	switch {
	case job.State != "xpcproxy":
		return 0, spawnSeen, nil
	case job.PID != spawnPID:
		return job.PID, time.Now(), nil
	case time.Since(spawnSeen) >= LaunchdSpawnTimeout:
		return spawnPID, spawnSeen, &LaunchdSpawnStuckError{PID: job.PID}
	default:
		return spawnPID, spawnSeen, nil
	}
}

func checkLaunchdStartupFailure(view ServiceView, initial loginservice.Observation, home string, initialRuns uint64, submitted bool, progress *startupProgress) error {
	job := view.Observation.Launchd
	attempted := job.Runs > initialRuns
	failed := launchdRunFailed(job)
	if view.Class == ServiceRetrying && attempted && failed {
		reason := "startup failure"
		if job.ExitCode != nil {
			// launchd's KeepAlive cannot exempt an exit status, so it
			// relaunches a refusing daemon; report the refusal itself.
			if refused := progress.refusal(*job.ExitCode, home); refused != nil {
				return fmt.Errorf("%w\nlaunchd relaunches it%s; %s", refused, launchdHistory(job), ServiceAdvice(initial))
			}
		}
		return fmt.Errorf("%s%s; launchd may retry; check %s/daemon.log; %s", reason, launchdHistory(job), home, ServiceAdvice(initial))
	}
	if view.Class == ServiceIdle && (attempted || !submitted) {
		return fmt.Errorf("service exited before becoming ready; inspect %s/daemon.log; configuration left in place", home)
	}
	if view.Class != ServiceTransition && view.Class != ServiceRetrying && view.Class != ServiceIdle {
		return view.MutationError()
	}
	if progress.stalled() {
		return fmt.Errorf("service startup made no log progress; last state=%s; inspect %s/daemon.log and %s", job.State, home, ServiceAdvice(initial))
	}
	return nil
}

func launchdRunFailed(job *loginservice.LaunchdObservation) bool {
	return job.Signal != nil || job.OSReason != "" || (job.ExitCode != nil && *job.ExitCode != 0)
}

func launchdHistory(job *loginservice.LaunchdObservation) string {
	if job.Signal != nil {
		return fmt.Sprintf(" (signal %d, runs=%d)", *job.Signal, job.Runs)
	}
	if job.ExitCode == nil {
		return fmt.Sprintf(" (%s, runs=%d)", job.OSReason, job.Runs)
	}
	return fmt.Sprintf(" (exit %d, runs=%d)", *job.ExitCode, job.Runs)
}
