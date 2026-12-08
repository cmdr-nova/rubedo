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
	"albedo/cli/internal/loginservice"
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
		return daemon.Attach(ctx, view.Discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) {
			return localdaemon.Rediscover(ctx, connector.options.HomeDir)
		})
	}
	if view.Class == localdaemon.NoService || view.Class == localdaemon.StandaloneBeside {
		return nil, &localdaemon.ServicePolicyChangedError{}
	}
	if view.Class != localdaemon.ServiceIdle && view.Class != localdaemon.ServiceTransition {
		return nil, view.MutationError()
	}
	mark := localdaemon.MarkLogStart(connector.options.HomeDir)
	if view.Class == localdaemon.ServiceIdle {
		// The manager may start the service on its own between observations;
		// re-observe before each mutation so a redundant start is not submitted.
		refresh := func() error {
			current, observeErr := localdaemon.ObserveService(ctx, connector.options.HomeDir)
			if observeErr != nil {
				return observeErr
			}
			view = current
			if view.Class != localdaemon.ServiceIdle && view.Class != localdaemon.ManagedService && view.Class != localdaemon.ServiceTransition {
				return view.MutationError()
			}
			return nil
		}
		if err = refresh(); err != nil {
			return nil, err
		}
		if view.Class == localdaemon.ServiceIdle && view.Observation.Properties["ActiveState"] == "failed" {
			if err = view.Unit.Run(ctx, "reset-failed"); err != nil {
				return nil, err
			}
		}
		if err = refresh(); err != nil {
			return nil, err
		}
		if view.Class == localdaemon.ServiceIdle {
			if err = view.Unit.Run(ctx, "start"); err != nil {
				return nil, fmt.Errorf("start may have been submitted: %w; inspect with albedo daemon status", err)
			}
		}
	}
	return localdaemon.AwaitManaged(ctx, connector.options.HomeDir, view.Discovery.Snapshot, mark)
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
	for {
		observation, err := view.Unit.Observe(ctx)
		if err != nil {
			return err
		}
		p := observation.Properties
		if (observation.File != loginservice.OwnedFile && observation.File != loginservice.DeclaredFile) || observation.Problem != "" || p["NeedDaemonReload"] != "no" {
			return errors.New("service contract changed during shutdown; inspect with albedo daemon status")
		}
		if id := p["InvocationID"]; id != "" && id != view.Observation.Properties["InvocationID"] {
			return errors.New("service invocation changed during shutdown; replacement left untouched")
		}
		if p["ActiveState"] == "inactive" && p["MainPID"] == "0" && p["Job"] == "" {
			return nil
		}
		if p["ActiveState"] == "failed" {
			return fmt.Errorf("service failed during shutdown: %s, status %s", p["Result"], p["ExecMainStatus"])
		}
		if p["SubState"] == "auto-restart" {
			return errors.New("service restarted after shutdown; inspect with albedo daemon status")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func (connector *connector) Install(parent context.Context) (string, error) {
	if err := connector.serviceOwnershipPreflight(); err != nil {
		return "", err
	}
	if loginservice.UsesLaunchd() {
		return connector.installLaunchd(parent)
	}
	if runtime.GOOS != "linux" {
		return "", errors.New("daemon service installation currently requires Linux systemd user services")
	}
	if err := localdaemon.ValidateServiceLauncher(connector.options); err != nil {
		return "", err
	}
	if _, err := localdaemon.LocalCommand(parent, connector.options); err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	defer func() { _ = lock.Close() }()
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
	// A file the manager has not loaded needs a reload even when unchanged,
	// as after an install whose own reload failed.
	if changed || loadedDrift || view.Observation.Properties["NeedDaemonReload"] != "no" || view.Class == localdaemon.UnloadedService {
		if err = view.Unit.Reload(ctx); err != nil {
			return fail(err)
		}
	}
	reloaded, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return fail(err)
	}
	if err = validateReloadedSystemd(reloaded); err != nil {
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
	if running {
		return "service definition refreshed without restarting the daemon; stop it with albedo daemon --stop, then run albedo", nil
	}
	if !newInstallation {
		return "service definition refreshed; the next albedo starts it", nil
	}
	return "installed " + view.Unit.Name() + "; starts with the user manager or albedo\n" + loginservice.LingerNote(ctx), nil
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
	observation := view.Observation
	installationClass := view.Class
	// A removal that could not reload left the old definition loaded.
	removed = view.Unit.RemovedButLoaded(observation)
	if removed {
		installationClass = localdaemon.UnloadedService
	}
	loadedDrift = observation.LoadedDefinition.Executable != "" && !localdaemon.SameServiceDefinition(observation.Definition, observation.LoadedDefinition)
	if observation.File == loginservice.OwnedFile && observation.Problem == "" && (observation.Properties["NeedDaemonReload"] == "yes" || loadedDrift) {
		loaded := observation
		loaded.Properties = maps.Clone(observation.Properties)
		loaded.Properties["NeedDaemonReload"] = "no"
		loaded.Definition = observation.LoadedDefinition
		installationClass = localdaemon.ClassifyService(loaded, view.Discovery)
	}
	allowed := installationClass == localdaemon.NoService || installationClass == localdaemon.ManagedService || installationClass == localdaemon.ServiceIdle || installationClass == localdaemon.StandaloneBeside || installationClass == localdaemon.UnloadedService
	if !allowed {
		return false, false, view.MutationError()
	}
	if view.Class == localdaemon.NoService && (view.Discovery.Kind == localdaemon.Running || view.Discovery.Kind == localdaemon.Stopping) {
		return false, false, errors.New("nothing installed: stop the standalone daemon with albedo daemon --stop, then run albedo daemon install")
	}
	return removed, loadedDrift, nil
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
	observation := view.Observation
	cleanupCtx, cleanupCancel := context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
	defer cleanupCancel()
	after, observeErr := view.Unit.Observe(cleanupCtx)
	details := "configuration left in place; inspect with albedo daemon status"
	if observeErr == nil {
		details = fmt.Sprintf("configuration left in place: state=%s main_pid=%s enablement=%s; inspect with albedo daemon status", after.Properties["ActiveState"], after.Properties["MainPID"], after.Properties["UnitFileState"])
		if after.Problem != "" {
			details += "; " + after.Problem
		}
	}
	unchangedProcess := after.Properties["MainPID"] == "0" && observation.Properties["MainPID"] == "0"
	if observation.Properties["MainPID"] != "0" && observation.Properties["InvocationID"] != "" {
		unchangedProcess = after.Properties["MainPID"] == observation.Properties["MainPID"] && after.Properties["InvocationID"] == observation.Properties["InvocationID"]
	}
	if !attemptedStartOrEnable && observeErr == nil && after.Problem == "" && unchangedProcess && after.Properties["Job"] == "" && view.Unit.Unchanged(info, data) && changed {
		var restoreErr error
		if observation.Info == nil {
			restoreErr = os.Remove(view.Unit.Path())
		} else {
			_, restoreErr = view.Unit.Publish(observation.Data)
		}
		if restoreErr == nil {
			restoreErr = view.Unit.Reload(cleanupCtx)
		}
		if restoreErr == nil {
			details = "previous configuration restored"
		} else {
			details = "configuration cleanup incomplete: " + restoreErr.Error()
		}
	}
	if observeErr != nil {
		details += "; manager state could not be observed: " + observeErr.Error()
	}
	return fmt.Errorf("service installation incomplete: %w; %s", cause, details)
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
	if view.Class != localdaemon.ManagedService && view.Class != localdaemon.ServiceIdle && view.Class != localdaemon.StandaloneBeside && view.Class != localdaemon.UnloadedService {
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
