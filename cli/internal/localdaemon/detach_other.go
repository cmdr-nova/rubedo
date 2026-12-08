//go:build !unix

package localdaemon

import (
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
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
