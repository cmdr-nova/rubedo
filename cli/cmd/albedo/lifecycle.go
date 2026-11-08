package main

import (
	"context"
	"errors"
	"sync"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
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
	found, err := localdaemon.Discover(ctx, connector.options.HomeDir)
	if err != nil {
		if _, compatibleFailure := errors.AsType[*daemon.CompatibilityError](err); !compatibleFailure || found.Kind != localdaemon.Running {
			return nil, err
		}
	}
	if found.Kind != localdaemon.Running {
		connector.chosen, err = checkedConnection(localdaemon.Launch(ctx, connector.options))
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
			return checkedConnection(localdaemon.Upgrade(ctx, connector.options, found.Snapshot))
		}
	}
	connector.chosen, err = checkedConnection(localdaemon.AttachOrLaunch(ctx, connector.options, found.Snapshot))
	return connector.chosen, err
}

func (connector *connector) Existing(ctx context.Context) (*daemon.Connection, error) {
	found, err := localdaemon.Discover(ctx, connector.options.HomeDir)
	if err != nil {
		if _, compatibleFailure := errors.AsType[*daemon.CompatibilityError](err); !compatibleFailure || found.Kind != localdaemon.Running {
			return nil, err
		}
	}
	if found.Kind != localdaemon.Running {
		return nil, nil
	}
	if found.Server.Protocol != daemon.ProtocolVersion {
		return nil, daemon.CheckCompatible(found.Server)
	}
	return daemon.Attach(ctx, found.Snapshot, nil)
}
