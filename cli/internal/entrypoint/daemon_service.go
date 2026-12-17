package entrypoint

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"runtime"
	"strconv"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/loginservice"
)

func (connector *connector) Serve(ctx context.Context) error {
	return localdaemon.Serve(ctx, connector.options)
}

func (connector *connector) Status(ctx context.Context) (localdaemon.ServiceStatus, error) {
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceStatus{}, err
	}
	if loginservice.UsesLaunchd() {
		status := launchdStatus(view)
		if note := localdaemon.ServiceOwnershipNote(view.Observation); note != "" {
			if status.Note != "" {
				status.Note += "; "
			}
			status.Note += note
		}
		return status, nil
	}
	mainPID, _ := strconv.Atoi(view.Observation.Properties["MainPID"])
	pid := 0
	if view.Discovery.Kind == localdaemon.Running || view.Discovery.Kind == localdaemon.Stopping {
		pid = view.Discovery.Snapshot.Pid
	}
	return localdaemon.ServiceStatus{Unit: view.Unit.Name(), Class: view.Class, State: view.Observation.Properties["ActiveState"], Pid: pid, MainPID: mainPID, Problem: view.Problem, Note: localdaemon.ServiceOwnershipNote(view.Observation)}, nil
}

func (connector *connector) attachManaged(ctx context.Context, snapshot daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	return daemon.Attach(ctx, snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) {
		return localdaemon.Rediscover(ctx, connector.options.HomeDir)
	})
}

func (connector *connector) startService(ctx context.Context) (*daemon.Connection, error) {
	if loginservice.UsesLaunchd() {
		return connector.startLaunchd(ctx)
	}
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, err
	}
	defer func() { _ = lock.Close() }()
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, err
	}
	if view.Class == localdaemon.ManagedService {
		return connector.attachManaged(ctx, view.Discovery.Snapshot)
	}
	if view.Class == localdaemon.NoService || view.Class == localdaemon.StandaloneBeside {
		return nil, &localdaemon.ServicePolicyChangedError{}
	}
	if view.Class != localdaemon.ServiceIdle && view.Class != localdaemon.ServiceTransition {
		return nil, view.MutationError()
	}
	mark := localdaemon.MarkLogStart(connector.options.HomeDir)
	if view.Class == localdaemon.ServiceIdle {
		if view, err = connector.startIdleSystemdService(ctx); err != nil {
			return nil, err
		}
	}
	return localdaemon.AwaitManaged(ctx, connector.options.HomeDir, view.Discovery.Snapshot, mark)
}

func (connector *connector) startIdleSystemdService(ctx context.Context) (localdaemon.ServiceView, error) {
	// The manager may start the service on its own between observations;
	// re-observe before each mutation so a redundant start is not submitted.
	view, err := connector.refreshStartableSystemd(ctx)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	if view.Class == localdaemon.ServiceIdle && view.Observation.Properties["ActiveState"] == "failed" {
		if err = view.Unit.Run(ctx, "reset-failed"); err != nil {
			return localdaemon.ServiceView{}, err
		}
	}
	view, err = connector.refreshStartableSystemd(ctx)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	if view.Class == localdaemon.ServiceIdle {
		if err = view.Unit.Run(ctx, "start"); err != nil {
			return localdaemon.ServiceView{}, fmt.Errorf("start may have been submitted: %w; inspect with albedo daemon status", err)
		}
	}
	return view, nil
}

func (connector *connector) refreshStartableSystemd(ctx context.Context) (localdaemon.ServiceView, error) {
	current, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	if current.Class != localdaemon.ServiceIdle && current.Class != localdaemon.ManagedService && current.Class != localdaemon.ServiceTransition {
		return localdaemon.ServiceView{}, current.MutationError()
	}
	return current, nil
}

func (connector *connector) Stop(parent context.Context, kernels bool) error {
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return err
	}
	defer func() { _ = lock.Close() }()
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return err
	}
	for view.Class == localdaemon.ServiceTransition {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
		view, err = localdaemon.ObserveService(ctx, connector.options.HomeDir)
		if err != nil {
			return err
		}
	}
	return connector.stopObserved(ctx, view, kernels)
}

func (connector *connector) stopObserved(ctx context.Context, view localdaemon.ServiceView, kernels bool) error {
	if loginservice.UsesLaunchd() {
		return connector.stopLaunchd(ctx, view, kernels)
	}
	if view.Class != localdaemon.NoService && view.Class != localdaemon.StandaloneBeside && view.Class != localdaemon.ManagedService && view.Class != localdaemon.ServiceIdle {
		return view.MutationError()
	}
	if view.Class == localdaemon.ServiceIdle || view.Discovery.Kind == localdaemon.Absent || view.Discovery.Kind == localdaemon.Stale {
		return nil
	}
	if view.Discovery.Kind == localdaemon.Stopping {
		return daemon.WaitForExit(ctx, view.Discovery.Snapshot.Pid)
	}
	connection, err := daemon.Attach(ctx, view.Discovery.Snapshot, nil)
	if err != nil {
		return err
	}
	defer connection.HTTPClient().CloseIdleConnections()
	if err = daemon.StopDaemon(ctx, connection, kernels); err != nil {
		return err
	}
	if err = daemon.WaitForExit(ctx, view.Discovery.Snapshot.Pid); err != nil {
		return err
	}
	if view.Class != localdaemon.ManagedService {
		return nil
	}
	return connector.awaitInactive(ctx, view)
}

func (connector *connector) awaitInactive(parent context.Context, view localdaemon.ServiceView) error {
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	expectedInvocation := view.Observation.Properties["InvocationID"]
	for {
		observation, err := view.Unit.Observe(ctx)
		if err != nil {
			return err
		}
		inactive, err := checkSystemdInactive(observation, expectedInvocation)
		if err != nil {
			return err
		}
		if inactive {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func checkSystemdInactive(observation loginservice.Observation, expectedInvocation string) (bool, error) {
	props := observation.Properties
	if (observation.File != loginservice.OwnedFile && observation.File != loginservice.DeclaredFile) || observation.Problem != "" || props["NeedDaemonReload"] != "no" {
		return false, errors.New("service contract changed during shutdown; inspect with albedo daemon status")
	}
	if id := props["InvocationID"]; id != "" && id != expectedInvocation {
		return false, errors.New("service invocation changed during shutdown; replacement left untouched")
	}
	if props["ActiveState"] == "inactive" && props["MainPID"] == "0" && props["Job"] == "" {
		return true, nil
	}
	if props["ActiveState"] == "failed" {
		return false, fmt.Errorf("service failed during shutdown: %s, status %s", props["Result"], props["ExecMainStatus"])
	}
	if props["SubState"] == "auto-restart" {
		return false, errors.New("service restarted after shutdown; inspect with albedo daemon status")
	}
	return false, nil
}

func (connector *connector) Install(parent context.Context) (string, error) {
	if err := connector.serviceOwnershipPreflight(); err != nil {
		return "", err
	}
	if loginservice.UsesLaunchd() {
		return connector.installLaunchd(parent)
	}
	if err := connector.preflightSystemdInstall(parent); err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	defer func() { _ = lock.Close() }()
	return connector.installSystemdLocked(ctx)
}

func (connector *connector) preflightSystemdInstall(parent context.Context) error {
	if runtime.GOOS != "linux" {
		return errors.New("daemon service installation currently requires Linux systemd user services")
	}
	if err := localdaemon.ValidateServiceLauncher(connector.options); err != nil {
		return err
	}
	_, err := localdaemon.LocalCommand(parent, connector.options)
	return err
}

func (connector *connector) installSystemdLocked(ctx context.Context) (string, error) {
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	removed, loadedDrift, err := validateSystemdInstallView(view, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	info, data, changed, err := publishSystemdUnit(view)
	if err != nil {
		return "", err
	}
	attemptedStartOrEnable := false
	fail := func(cause error) (string, error) {
		return "", formatSystemdInstallFailure(ctx, view, info, data, changed, attemptedStartOrEnable, cause)
	}
	reloaded, err := connector.reloadAndValidateSystemd(ctx, view, changed, loadedDrift)
	if err != nil {
		return fail(err)
	}
	newInstallation := view.Class == localdaemon.NoService || view.Class == localdaemon.UnloadedService || removed
	attempted, running, err := connector.activateSystemdUnit(ctx, view, reloaded, newInstallation)
	if attempted {
		attemptedStartOrEnable = true
	}
	if err != nil {
		return fail(err)
	}
	return formatSystemdInstallResult(ctx, view.Unit.Name(), newInstallation, running), nil
}

func (connector *connector) reloadAndValidateSystemd(ctx context.Context, view localdaemon.ServiceView, changed, loadedDrift bool) (localdaemon.ServiceView, error) {
	// A file the manager has not loaded needs a reload even when unchanged,
	// as after an install whose own reload failed.
	if changed || loadedDrift || view.Observation.Properties["NeedDaemonReload"] != "no" || view.Class == localdaemon.UnloadedService {
		if err := view.Unit.Reload(ctx); err != nil {
			return localdaemon.ServiceView{}, err
		}
	}
	reloaded, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	if err = validateReloadedSystemd(reloaded); err != nil {
		return localdaemon.ServiceView{}, err
	}
	return reloaded, nil
}

func formatSystemdInstallResult(ctx context.Context, unitName string, newInstallation, running bool) string {
	if running {
		return "service definition refreshed without restarting the daemon; stop it with albedo daemon --stop, then run albedo"
	}
	if !newInstallation {
		return "service definition refreshed; the next albedo starts it"
	}
	return "installed " + unitName + "; starts with the user manager or albedo\n" + loginservice.LingerNote(ctx)
}

func validateSystemdInstallView(view localdaemon.ServiceView, homeDir string) (removed, loadedDrift bool, err error) {
	if view.Observation.File != loginservice.OwnedFile && view.Observation.File != loginservice.AbsentFile {
		return false, false, view.Observation.FileOwnershipError()
	}
	if !view.Observation.Available {
		return false, false, errors.New("systemd user manager is unavailable")
	}
	if (view.Discovery.Kind == localdaemon.Absent || view.Discovery.Kind == localdaemon.Stale) && localdaemon.HomeHeld(homeDir) {
		return false, false, errors.New("another daemon or a maintenance command is using this Albedo data directory. The installer made no changes")
	}
	installationClass, removed, loadedDrift := effectiveSystemdInstallClass(view)
	if !allowedSystemdInstallClass(installationClass) {
		return false, false, view.MutationError()
	}
	if view.Class == localdaemon.NoService && (view.Discovery.Kind == localdaemon.Running || view.Discovery.Kind == localdaemon.Stopping) {
		return false, false, errors.New("nothing installed: stop the standalone daemon with albedo daemon --stop, then run albedo daemon install")
	}
	return removed, loadedDrift, nil
}

func effectiveSystemdInstallClass(view localdaemon.ServiceView) (localdaemon.ServiceClass, bool, bool) {
	observation := view.Observation
	installationClass := view.Class
	// A removal that could not reload left the old definition loaded.
	removed := view.Unit.RemovedButLoaded(observation)
	if removed {
		installationClass = localdaemon.UnloadedService
	}
	loadedDrift := observation.LoadedDefinition.Executable != "" && !localdaemon.SameServiceDefinition(observation.Definition, observation.LoadedDefinition)
	if observation.File == loginservice.OwnedFile && observation.Problem == "" && (observation.Properties["NeedDaemonReload"] == "yes" || loadedDrift) {
		loaded := observation
		loaded.Properties = maps.Clone(observation.Properties)
		loaded.Properties["NeedDaemonReload"] = "no"
		loaded.Definition = observation.LoadedDefinition
		installationClass = localdaemon.ClassifyService(loaded, view.Discovery)
	}
	return installationClass, removed, loadedDrift
}

func allowedSystemdInstallClass(class localdaemon.ServiceClass) bool {
	switch class {
	case localdaemon.NoService, localdaemon.ManagedService, localdaemon.ServiceIdle, localdaemon.StandaloneBeside, localdaemon.UnloadedService:
		return true
	case localdaemon.ServiceTransition, localdaemon.ServiceRetrying, localdaemon.UnsafeService, localdaemon.UnknownService:
		return false
	}
	return false
}

func publishSystemdUnit(view localdaemon.ServiceView) (os.FileInfo, []byte, bool, error) {
	definition, err := view.Unit.Capture()
	if err != nil {
		return nil, nil, false, err
	}
	data, err := view.Unit.Render(definition)
	if err != nil {
		return nil, nil, false, err
	}
	info := view.Observation.Info
	changed := !bytes.Equal(view.Observation.Data, data)
	if changed {
		info, err = view.Unit.Publish(data)
		if err != nil {
			return nil, nil, false, fmt.Errorf("unit publication may have completed: %w; inspect with albedo daemon status", err)
		}
	}
	return info, data, changed, nil
}

func formatSystemdInstallFailure(ctx context.Context, view localdaemon.ServiceView, info os.FileInfo, data []byte, changed, attemptedStartOrEnable bool, cause error) error {
	cleanupCtx, cleanupCancel := context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
	defer cleanupCancel()
	after, observeErr := view.Unit.Observe(cleanupCtx)
	details := describeSystemdInstallState(after, observeErr)
	if observeErr == nil && canRestoreSystemdUnit(view, after, info, data, changed, attemptedStartOrEnable) {
		details = restoreSystemdUnit(cleanupCtx, view)
	}
	if observeErr != nil {
		details += "; manager state could not be observed: " + observeErr.Error()
	}
	return fmt.Errorf("service installation incomplete: %w; %s", cause, details)
}

func describeSystemdInstallState(after loginservice.Observation, observeErr error) string {
	if observeErr != nil {
		return "configuration left in place; inspect with albedo daemon status"
	}
	details := fmt.Sprintf("configuration left in place: state=%s main_pid=%s enablement=%s; inspect with albedo daemon status", after.Properties["ActiveState"], after.Properties["MainPID"], after.Properties["UnitFileState"])
	if after.Problem != "" {
		details += "; " + after.Problem
	}
	return details
}

func canRestoreSystemdUnit(view localdaemon.ServiceView, after loginservice.Observation, info os.FileInfo, data []byte, changed, attemptedStartOrEnable bool) bool {
	if !changed || attemptedStartOrEnable || after.Problem != "" || after.Properties["Job"] != "" {
		return false
	}
	return systemdProcessUnchanged(view.Observation, after) && view.Unit.Unchanged(info, data)
}

func systemdProcessUnchanged(before, after loginservice.Observation) bool {
	if before.Properties["MainPID"] != "0" && before.Properties["InvocationID"] != "" {
		return after.Properties["MainPID"] == before.Properties["MainPID"] && after.Properties["InvocationID"] == before.Properties["InvocationID"]
	}
	return after.Properties["MainPID"] == "0" && before.Properties["MainPID"] == "0"
}

func restoreSystemdUnit(ctx context.Context, view localdaemon.ServiceView) string {
	var restoreErr error
	if view.Observation.Info == nil {
		restoreErr = os.Remove(view.Unit.Path())
	} else {
		_, restoreErr = view.Unit.Publish(view.Observation.Data)
	}
	if restoreErr == nil {
		restoreErr = view.Unit.Reload(ctx)
	}
	if restoreErr == nil {
		return "previous configuration restored"
	}
	return "configuration cleanup incomplete: " + restoreErr.Error()
}

func validateReloadedSystemd(reloaded localdaemon.ServiceView) error {
	after := reloaded.Observation
	if reloaded.Class == localdaemon.UnknownService {
		return reloaded.MutationError()
	}
	if after.File != loginservice.OwnedFile || after.Problem != "" || after.Properties["LoadState"] != "loaded" || after.Properties["NeedDaemonReload"] != "no" {
		if after.Properties["LoadState"] != "loaded" {
			return fmt.Errorf("user manager did not load %s; check its unit search path", reloaded.Unit.Path())
		}
		return fmt.Errorf("loaded service contract was not accepted: %s", after.Problem)
	}
	class := reloaded.Class
	if class != localdaemon.ManagedService && class != localdaemon.ServiceIdle && class != localdaemon.StandaloneBeside {
		return errors.New("service state changed during installation; inspect with albedo daemon status")
	}
	return nil
}

func (connector *connector) activateSystemdUnit(ctx context.Context, view, reloaded localdaemon.ServiceView, newInstallation bool) (attempted, running bool, err error) {
	after := reloaded.Observation
	running = reloaded.Discovery.Kind == localdaemon.Running
	if !running && newInstallation {
		attempted = true
		mark := localdaemon.MarkLogStart(connector.options.HomeDir)
		if after.Properties["ActiveState"] == "failed" {
			if err = view.Unit.Run(ctx, "reset-failed"); err != nil {
				return attempted, running, err
			}
		}
		if err = view.Unit.Run(ctx, "start"); err != nil {
			return attempted, running, err
		}
		connection, readyErr := localdaemon.AwaitManaged(ctx, connector.options.HomeDir, view.Discovery.Snapshot, mark)
		if readyErr != nil {
			return attempted, running, readyErr
		}
		connection.HTTPClient().CloseIdleConnections()
	}
	// Enable even a running service: an earlier install may have started it
	// and then failed before enabling it.
	if after.Properties["UnitFileState"] != "enabled" {
		attempted = true
		if err = view.Unit.Run(ctx, "enable"); err != nil {
			return attempted, running, err
		}
	}
	return attempted, running, nil
}

func (connector *connector) Uninstall(parent context.Context) (string, error) {
	if err := connector.serviceOwnershipPreflight(); err != nil {
		return "", err
	}
	if loginservice.UsesLaunchd() {
		return connector.uninstallLaunchd(parent)
	}
	if runtime.GOOS != "linux" {
		return "", errors.New("daemon service installation currently requires Linux")
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	defer func() { _ = lock.Close() }()
	return connector.uninstallSystemdLocked(ctx)
}

func (connector *connector) uninstallSystemdLocked(ctx context.Context) (string, error) {
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	if view.Observation.File != loginservice.OwnedFile && view.Observation.File != loginservice.AbsentFile {
		return "", view.Observation.FileOwnershipError()
	}
	if view.Class == localdaemon.NoService {
		return "no daemon service is installed", nil
	}
	if view.Unit.RemovedButLoaded(view.Observation) {
		// An earlier uninstall removed the file but could not reload.
		if err = view.Unit.Reload(ctx); err != nil {
			return "", fmt.Errorf("service file already removed but reload failed: %w", err)
		}
		return "removed daemon service; kernels are kept and the next albedo starts standalone", nil
	}
	if !allowedSystemdInstallClass(view.Class) {
		return "", view.MutationError()
	}
	if view.Class == localdaemon.ManagedService {
		if err = connector.stopObserved(ctx, view, false); err != nil {
			return "", err
		}
	}
	if err = disableAndRemoveSystemdUnit(ctx, view); err != nil {
		return "", err
	}
	return "removed daemon service; kernels are kept and the next albedo starts standalone", nil
}

func systemdUnchangedAndIdle(view localdaemon.ServiceView, after loginservice.Observation) bool {
	return after.Problem == "" && after.File == loginservice.OwnedFile && after.Properties["MainPID"] == "0" && after.Properties["Job"] == "" && after.Properties["NeedDaemonReload"] != "yes" && view.Unit.Unchanged(view.Observation.Info, view.Observation.Data)
}

func disableAndRemoveSystemdUnit(ctx context.Context, view localdaemon.ServiceView) error {
	after, err := view.Unit.Observe(ctx)
	if err != nil {
		return err
	}
	if !systemdUnchangedAndIdle(view, after) {
		return errors.New("service changed during uninstall; registration left intact")
	}
	if err = view.Unit.Run(ctx, "disable"); err != nil {
		return fmt.Errorf("disable may have partially applied: %w; inspect with albedo daemon status", err)
	}
	after, err = view.Unit.Observe(ctx)
	if err != nil {
		return err
	}
	if !systemdUnchangedAndIdle(view, after) {
		return errors.New("service changed after disable; file left intact")
	}
	if err = os.Remove(view.Unit.Path()); err != nil {
		return err
	}
	if err = view.Unit.Reload(ctx); err != nil {
		return fmt.Errorf("service file removed but reload failed: %w", err)
	}
	return nil
}

func (connector *connector) serviceOwnershipPreflight() error {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		return nil
	}
	unit, err := loginservice.ForDaemon(connector.options.HomeDir)
	if err != nil {
		return err
	}
	return unit.CheckFileOwnership()
}
