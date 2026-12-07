//go:build unix

package localdaemon

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

func ValidateServiceLauncher(options LocalOptions) error {
	selected := os.Getenv("ALBEDO_DAEMON")
	if selected == "" {
		return errors.New("daemon services require ALBEDO_DAEMON pointing to a packaged exec launcher")
	}
	if os.Getenv("ALBEDO_APPIMAGE_DAEMON") != "" || os.Getenv("APPIMAGE") != "" {
		return errors.New("AppImage daemon services are not supported")
	}
	if options.ProjectRoot != "" {
		candidate, _ := filepath.EvalSymlinks(selected)
		checkout, _ := filepath.EvalSymlinks(filepath.Join(options.ProjectRoot, "apps/albedo/priv/bin/albedo-daemon"))
		if candidate != "" && candidate == checkout {
			return errors.New("checkout gleam launchers are not supported by daemon services")
		}
	}
	return nil
}

func Serve(ctx context.Context, options LocalOptions) error {
	if err := ValidateServiceLauncher(options); err != nil {
		return err
	}
	cmd, err := LocalCommand(ctx, options)
	if err != nil {
		return err
	}
	environment := make([]string, 0, len(cmd.Env))
	for _, entry := range cmd.Env {
		key, _, _ := strings.Cut(entry, "=")
		if key == "ALBEDO_PARENT_PID" || strings.HasPrefix(key, "ALBEDO_STANDBY") {
			continue
		}
		environment = append(environment, entry)
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	passFileLimit()
	//nolint:gosec // G204: execs validated daemon launcher executable
	return syscall.Exec(cmd.Path, cmd.Args, environment)
}
