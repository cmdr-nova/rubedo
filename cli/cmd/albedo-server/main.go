package main

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"syscall"

	"github.com/spf13/cobra"

	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/config"
)

var buildRoot string

func main() {
	_ = os.Unsetenv("OSC7577_TOKEN")
	cmd := &cobra.Command{Use: "albedo-server", Short: "run the Albedo daemon in the foreground", SilenceUsage: true, SilenceErrors: true, RunE: func(_ *cobra.Command, args []string) error {
		// A configured launcher may itself be a package wrapper or a symlink.
		// Detect re-entry after exec while allowing other server processes.
		pid := strconv.Itoa(os.Getpid())
		if os.Getenv("ALBEDO_SERVER_EXEC_PID") == pid {
			return errors.New("ALBEDO_DAEMON launched albedo-server recursively; select the underlying daemon runtime instead")
		}
		if err := os.Setenv("ALBEDO_SERVER_EXEC_PID", pid); err != nil {
			return err
		}
		path, err := localdaemon.RuntimeExecutable(config.ProjectRoot(buildRoot))
		if err != nil {
			return err
		}
		if os.Getenv("ALBEDO_STANDBY_SERVE") == "" {
			if err = os.Setenv("ALBEDO_HOME", config.HomeDir()); err != nil {
				return err
			}
		}
		if os.Getenv("ALBEDO_STANDBY_SERVE") == "" {
			if err := localdaemon.PrepareDaemonLog(config.HomeDir()); err != nil {
				return err
			}
		}
		//nolint:gosec // G204: execs the resolved daemon runtime executable
		return syscall.Exec(path, append([]string{path}, args...), os.Environ())
	}}
	cmd.CompletionOptions.DisableDefaultCmd = true
	if err := cmd.Execute(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
