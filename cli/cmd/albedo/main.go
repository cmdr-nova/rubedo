// Command albedo wires the services and reports command failures once.
package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/cli"
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/storage"
	"albedo/cli/internal/terminal"
)

var buildRoot string // Embedded via -ldflags "-X main.buildRoot=...".

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
func run(args []string) error {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	streams := cli.Streams{In: os.Stdin, Out: os.Stdout, Err: os.Stderr}
	home := config.HomeDir()
	term := &terminal.Service{In: streams.In, Out: streams.Out, Err: streams.Err, Capable: terminal.IsTTY(streams.In, streams.Out), Home: home}
	if os.Getenv("ALBEDO_NO_BROWSER") == "" {
		term.OpenBrowser = config.OpenBrowser
	}
	options := localdaemon.LocalOptions{HomeDir: home, ProjectRoot: findProjectRoot()}
	connection := &connector{
		options: options,
		term:    term,
		acpMode: len(args) > 0 && args[0] == "acp",
	}
	application := &app.Service{Connect: connection.Connect, Existing: connection.Existing}
	store := &storage.Service{
		Command: func(ctx context.Context, args ...string) (*exec.Cmd, error) {
			return localdaemon.LocalCommand(ctx, options, args...)
		},
		Home: home, Now: time.Now,
		Running: func() (bool, error) {
			found, err := localdaemon.Discover(ctx, home)
			if _, compatibilityFailure := errors.AsType[*daemon.CompatibilityError](err); compatibilityFailure && found.Kind == localdaemon.Running {
				return true, nil
			}
			return found.Kind == localdaemon.Running, err
		},
		DeleteSessions: application.DeleteSessions,
		OnlineReport:   application.StorageReport,
	}
	workspace, err := os.Getwd()
	if err != nil {
		workspace = "."
	}
	return cli.Execute(ctx, args, cli.Dependencies{Lifecycle: connection, Application: application, Storage: store, Terminal: term, Workspace: workspace, ProjectRoot: options.ProjectRoot}, streams)
}
