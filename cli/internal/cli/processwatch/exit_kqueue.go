//go:build darwin || dragonfly || freebsd || netbsd || openbsd

package processwatch

import (
	"errors"
	"time"

	"golang.org/x/sys/unix"
)

// WatchExit registers for the exit of the process that has pid now, through
// kqueue's EVFILT_PROC filter with NOTE_EXIT. kevent(2) reports ESRCH for a
// process that does not exist, and an exit after the registration is queued
// even when it happens before Wait. The kernels attach the registration to
// the process itself, so a process that later takes the PID does not end the
// wait, though the manual page does not promise it. It is also silent on a
// process that is already a zombie: such a registration either fails, fires
// at once, or never fires, and the last ends the wait at its deadline, which
// the caller reports as an exit not established.
func WatchExit(pid int) (ExitWatch, error) {
	kq, err := unix.Kqueue()
	if err != nil {
		return nil, err
	}
	var change unix.Kevent_t
	unix.SetKevent(&change, pid, unix.EVFILT_PROC, unix.EV_ADD|unix.EV_ONESHOT)
	change.Fflags = unix.NOTE_EXIT
	if _, err := unix.Kevent(kq, []unix.Kevent_t{change}, nil, nil); err != nil {
		_ = unix.Close(kq)
		if errors.Is(err, unix.ESRCH) {
			return nil, ErrGone
		}
		return nil, err
	}
	return kqueueWatch(kq), nil
}

type kqueueWatch int

// Wait reports whether the watched process exited within d.
func (k kqueueWatch) Wait(d time.Duration) bool {
	deadline := time.Now().Add(d)
	events := make([]unix.Kevent_t, 1)
	for {
		timeout := unix.NsecToTimespec(max(time.Until(deadline), 0).Nanoseconds())
		n, err := unix.Kevent(int(k), nil, events, &timeout)
		switch {
		case errors.Is(err, unix.EINTR) && time.Now().Before(deadline):
			continue
		case err != nil || n == 0:
			return false
		case events[0].Filter == unix.EVFILT_PROC && events[0].Fflags&unix.NOTE_EXIT != 0:
			return true
		case events[0].Flags&unix.EV_ERROR != 0:
			return false
		}
	}
}

func (k kqueueWatch) Close() error { return unix.Close(int(k)) }
