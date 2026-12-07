//go:build linux

package cli

import (
	"errors"
	"math"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// openPidfd holds the process that has pid now. A signal through the handle
// reaches that process only, even after it exits and another takes the PID.
func openPidfd(pid int) (processHandle, error) {
	fd, err := unix.PidfdOpen(pid, 0)
	switch {
	case err == nil:
		return pidfd(fd), nil
	case errors.Is(err, unix.ESRCH):
		return nil, errProcessGone
	case errors.Is(err, unix.ENOSYS), errors.Is(err, unix.EINVAL), errors.Is(err, unix.EPERM):
		return nil, errNoProcessHandle
	}
	return nil, err
}

type pidfd int

func (p pidfd) Signal(signal syscall.Signal) error {
	err := unix.PidfdSendSignal(int(p), signal, nil, 0)
	if errors.Is(err, unix.ESRCH) {
		return errProcessGone
	}
	return err
}

// Wait reports whether the process exited within d. A pidfd reads as ready
// once its process exits.
func (p pidfd) Wait(d time.Duration) bool {
	if p < 0 || int(p) > math.MaxInt32 {
		return false
	}
	fd := int32(p) //nolint:gosec // G115: bounds-checked above
	deadline := time.Now().Add(d)
	for {
		timeout := max(time.Until(deadline).Milliseconds(), 0)
		ready, err := unix.Poll([]unix.PollFd{{Fd: fd, Events: unix.POLLIN}}, int(timeout))
		if errors.Is(err, unix.EINTR) && time.Now().Before(deadline) {
			continue
		}
		return err == nil && ready > 0
	}
}

func (p pidfd) Close() error { return unix.Close(int(p)) }

// watchExit watches pid through a pidfd, which reads as ready once the
// process exits.
func watchExit(pid int) (exitWatch, error) { return openPidfd(pid) }
