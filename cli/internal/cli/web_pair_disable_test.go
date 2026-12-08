package cli

import (
	"context"
	"errors"
	"io"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func TestPairDisableReportsStoppedDaemonWithoutStartingIt(t *testing.T) {
	deps := Dependencies{
		Application: &app.Service{
			Connect: func(context.Context) (*daemon.Connection, error) {
				t.Fatal("pair disable tried to start the daemon")
				return nil, errors.New("unexpected launch")
			},
			Existing: func(context.Context) (*daemon.Connection, error) {
				return nil, nil //nolint:nilnil // Existing returns (nil, nil) when no daemon is running
			},
		},
	}
	err := Execute(t.Context(), []string{"pair", "disable"}, deps, Streams{Out: io.Discard, Err: io.Discard})
	if !errors.Is(err, errPairDisableNoDaemon) {
		t.Fatalf("pair disable returned %v for a stopped daemon", err)
	}
}
