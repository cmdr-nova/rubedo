//go:build !unix

package localdaemon

import (
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
)

func detach(cmd *exec.Cmd) {}

func passFileLimit() {}

// ownsHome cannot read the home lock here; assume its recorded owner is live.
func ownsHome(string, int) bool { return true }

func tryLauncherLock(*os.File) (bool, error) {
	return false, errors.New("local daemon launch requires a platform with advisory file locks")
}
func endpointGone(error) bool { return false }

func handOver(context.Context, LocalOptions, *exec.Cmd, *os.File) (*net.UnixConn, <-chan error, bool) {
	return nil, nil, false
}

func startStandby(context.Context, LocalOptions) {}

func HomeHeld(string) bool { return true }

// recordedDaemonGone cannot check the record's process here; assume it runs.
func recordedDaemonGone(string, int) bool { return false }

func PrepareDaemonLog(string) error { return nil }

func lockDaemonLog(home string) (*os.File, error) {
	return os.OpenFile(filepath.Join(home, "daemon-log.lock"), os.O_CREATE|os.O_RDWR, 0o600)
}

func Serve(context.Context, LocalOptions) error { return errors.New("daemon services require Linux") }

func ValidateServiceLauncher(LocalOptions) error { return errors.New("daemon services require Linux") }
