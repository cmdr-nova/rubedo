//go:build unix

package localdaemon

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

// PrepareDaemonLog rotates service output before exec, preserving terminal output.
func PrepareDaemonLog(home string) error {
	//nolint:gosec // G703: stats daemon.log in configured Albedo home directory
	info, err := os.Stat(filepath.Join(home, "daemon.log"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var outputs []int
	for _, stream := range []*os.File{os.Stdout, os.Stderr} {
		inherited, statErr := stream.Stat()
		if statErr == nil && os.SameFile(info, inherited) {
			outputs = append(outputs, int(stream.Fd()))
		}
	}
	if len(outputs) == 0 {
		return nil
	}
	file, err := openDaemonLog(home)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()
	for _, fd := range outputs {
		if err := redirect(int(file.Fd()), fd); err != nil {
			return err
		}
	}
	return nil
}

func lockDaemonLog(home string) (*os.File, error) {
	//nolint:gosec // G304: opens daemon-log.lock in configured Albedo home directory
	file, err := os.OpenFile(filepath.Join(home, "daemon-log.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX); err != nil {
		_ = file.Close()
		return nil, err
	}
	return file, nil
}
