package entrypoint

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"albedo/cli/internal/cli"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/terminal"
)

// connector chooses whether to attach, launch, or offer a daemon upgrade.
type connector struct {
	chosen  *daemon.Connection
	term    *terminal.Service
	options localdaemon.LocalOptions
	mu      sync.Mutex
	acpMode bool
}

// A daemon serving another contract would fail later, in whichever
// response first differs; refuse it here and name the side to update.
func checkedConnection(conn *daemon.Connection, err error) (*daemon.Connection, error) {
	if err == nil {
		if err = daemon.CheckAPI(conn); err != nil {
			conn.HTTPClient().CloseIdleConnections()
			return nil, err
		}
	}
	return conn, err
}

func (connector *connector) Connect(ctx context.Context) (*daemon.Connection, error) {
	connector.mu.Lock()
	defer connector.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if connector.chosen != nil {
		return connector.chosen, nil
	}
	parent := ctx
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	for {
		connection, retry, err := connector.connectStep(ctx, parent)
		if err != nil {
			return nil, err
		}
		if retry {
			continue
		}
		return connection, nil
	}
}

func (connector *connector) connectStep(ctx, parent context.Context) (*daemon.Connection, bool, error) {
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, false, err
	}
	if view.Class == localdaemon.NoService {
		connection, directErr := connector.connectDirect(parent, view.Discovery)
		if _, changed := errors.AsType[*localdaemon.ServicePolicyChangedError](directErr); changed {
			return nil, true, nil
		}
		return connection, false, directErr
	}
	if view.Discovery.Kind == localdaemon.Running {
		connection, attachErr := connector.attachRunningService(ctx, view)
		return connection, false, attachErr
	}
	if loginservice.UsesLaunchd() {
		if startPolicyErr := view.LaunchdStartError(); startPolicyErr != nil {
			return nil, false, startPolicyErr
		}
		if view.Class == localdaemon.UnloadedService || view.Class == localdaemon.ServiceRetrying || view.Class == localdaemon.ServiceTransition {
			return connector.startAndCheckService(ctx)
		}
	}
	if view.Class == localdaemon.ServiceTransition {
		if err := waitServiceTransition(ctx); err != nil {
			return nil, false, err
		}
		return nil, true, nil
	}
	if view.Class != localdaemon.ServiceIdle {
		return nil, false, view.MutationError()
	}
	return connector.startAndCheckService(ctx)
}

func (connector *connector) attachRunningService(ctx context.Context, view localdaemon.ServiceView) (*daemon.Connection, error) {
	connector.warnRunningService(view)
	connection, err := checkedConnection(connector.attachManaged(ctx, view.Discovery.Snapshot))
	connector.chosen = connection
	return connector.chosen, err
}

func (connector *connector) warnRunningService(view localdaemon.ServiceView) {
	if view.Class != localdaemon.ManagedService {
		reason := view.Problem
		if reason == "" {
			reason = "service registration does not match this daemon"
		}
		_, _ = fmt.Fprintf(connector.term.Err, "daemon service %s: %s; attaching without restarting the daemon\n", view.Unit.Name(), reason)
		return
	}
	running := daemon.BuildIdentity{Build: view.Discovery.Snapshot.Build, Digest: view.Discovery.Snapshot.Digest}
	if !connector.acpMode && daemon.BuildMismatch(running, selectedBuild(connector.options.ProjectRoot)) {
		_, _ = fmt.Fprintf(connector.term.Err, "daemon service %s runs a different build; the build its service would start may differ from this CLI. Restart with albedo daemon --stop, then albedo.\n", view.Unit.Name())
	}
}

func (connector *connector) startAndCheckService(ctx context.Context) (*daemon.Connection, bool, error) {
	launchCtx, done := connector.launching(ctx, "starting")
	connection, err := connector.startService(launchCtx)
	done()
	if _, changed := errors.AsType[*localdaemon.ServicePolicyChangedError](err); changed {
		return nil, true, nil
	}
	if err != nil {
		return nil, false, err
	}
	connector.chosen, err = checkedConnection(connection, nil)
	return connector.chosen, false, err
}

func waitServiceTransition(ctx context.Context) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(100 * time.Millisecond):
		return nil
	}
}

func (connector *connector) connectDirect(ctx context.Context, found localdaemon.Discovery) (*daemon.Connection, error) {
	var err error
	if found.Kind != localdaemon.Running {
		launchCtx, done := connector.launching(ctx, "starting")
		connector.chosen, err = checkedConnection(localdaemon.Launch(launchCtx, connector.options))
		done()
		return connector.chosen, err
	}
	// An unknown protocol cannot safely authorize the shutdown operation.
	if found.Server.Protocol != daemon.ProtocolVersion {
		return nil, daemon.CheckCompatible(found.Server)
	}
	// A restart offer needs a reason: a provable build difference,
	// or a difference no digest or label can rule out. Proven
	// sameness attaches and keeps the running sessions warm.
	selected := selectedBuild(connector.options.ProjectRoot)
	running := daemon.BuildIdentity{Build: found.Snapshot.Build, Digest: found.Snapshot.Digest}
	if !connector.acpMode && daemon.BuildMismatch(running, selected) {
		restart, confirmErr := connector.term.ConfirmRestart(ctx, found.Snapshot, selected)
		if confirmErr != nil {
			return nil, confirmErr
		}
		if restart {
			var conn *daemon.Connection
			launchCtx, done := connector.launching(ctx, "restarting")
			conn, err = checkedConnection(localdaemon.Upgrade(launchCtx, connector.options, found.Snapshot))
			done()
			if err == nil {
				// A gateway reconnects to the new daemon by itself, but it
				// keeps its own binary; replace one from the old build too.
				if replaced, webErr := cli.ReplaceStaleWeb(ctx, connector.options.ProjectRoot); webErr != nil {
					_, _ = fmt.Fprintf(connector.term.Err, "could not restart albedo web: %v\n", webErr)
				} else if replaced {
					_, _ = fmt.Fprintln(connector.term.Err, "Restarted albedo web on this build.")
				}
			}
			return conn, err
		}
	}
	launchCtx, done := connector.launching(ctx, "starting")
	connector.chosen, err = checkedConnection(localdaemon.AttachOrLaunch(launchCtx, connector.options, found.Snapshot))
	done()
	return connector.chosen, err
}

// launching shows the terminal's launch line while a start runs under the
// returned context, except to an editor reading ACP, and done clears it.
func (connector *connector) launching(ctx context.Context, verb string) (context.Context, func()) {
	if connector.acpMode {
		return ctx, func() {}
	}
	return connector.term.ShowLaunch(ctx, verb)
}

func (connector *connector) Existing(ctx context.Context) (*daemon.Connection, error) {
	found, err := localdaemon.Discover(ctx, connector.options.HomeDir)
	if err != nil {
		if _, compatibleFailure := errors.AsType[*daemon.CompatibilityError](err); !compatibleFailure || found.Kind != localdaemon.Running {
			return nil, err
		}
	}
	if found.Kind != localdaemon.Running {
		return nil, nil //nolint:nilnil // Existing returns (nil, nil) when no daemon is running per the app.DaemonLifecycle contract
	}
	if found.Server.Protocol != daemon.ProtocolVersion {
		return nil, daemon.CheckCompatible(found.Server)
	}
	return daemon.Attach(ctx, found.Snapshot, nil)
}
