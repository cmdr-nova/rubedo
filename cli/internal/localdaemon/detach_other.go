//go:build !unix

package localdaemon

import (
	"errors"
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
func endpointRefused(error) bool { return false }
