package cli

import (
	"fmt"
	"os"
	"syscall"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
)

type loginService = loginservice.Service

func userLoginService(role string) (loginService, error) {
	return loginservice.For(role, config.HomeDir())
}

// serverLock holds a per-home listener lock until the foreground server exits.
func serverLock(role string) (*os.File, error) {
	home := config.HomeDir()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil, err
	}
	lock, err := root.OpenFile(role+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	_ = root.Close()
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = lock.Close()
		return nil, fmt.Errorf("albedo %s is already running", role)
	}
	return lock, nil
}
