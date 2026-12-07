package cli

import (
	"fmt"
	"os"
	"path/filepath"
	"syscall"

	"albedo/cli/internal/config"
	"albedo/cli/internal/loginservice"
)

type loginService = loginservice.Service

func userLoginService(role string) (loginService, error) {
	return loginservice.For(role, config.HomeDir())
}

// serverLock holds a per-home listener lock until the foreground server exits.
func serverLock(role string) (*os.File, error) {
	if err := os.MkdirAll(config.HomeDir(), 0o700); err != nil {
		return nil, err
	}
	lock, err := os.OpenFile(filepath.Join(config.HomeDir(), role+".lock"), os.O_CREATE|os.O_RDWR, 0o600) //nolint:gosec // G304: lock path inside config.HomeDir()
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = lock.Close()
		return nil, fmt.Errorf("albedo %s is already running", role)
	}
	return lock, nil
}
