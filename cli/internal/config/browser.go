package config

import (
	"context"
	"os/exec"
	"runtime"
)

// OpenBrowser opens a URL in the system's default browser.
func OpenBrowser(url string) {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.CommandContext(context.Background(), "open", url) //nolint:gosec // opens URL in system default browser
	case "windows":
		cmd = exec.CommandContext(context.Background(), "cmd", "/c", "start", "", url) //nolint:gosec // opens URL in system default browser
	default:
		cmd = exec.CommandContext(context.Background(), "xdg-open", url) //nolint:gosec // opens URL in system default browser
	}
	if err := cmd.Start(); err == nil {
		go func() { _ = cmd.Wait() }()
	}
}
