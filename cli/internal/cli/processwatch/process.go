// Package processwatch observes and signals the process identified by a PID.
package processwatch

import (
	"errors"
	"syscall"
	"time"
)

// Handle holds one process. A signal through it never reaches another
// process that later takes the same PID.
type Handle interface {
	Signal(syscall.Signal) error
	// Wait reports whether the process exited within the duration.
	Wait(time.Duration) bool
	Close() error
}

var (
	// ErrGone is a process that has already exited.
	ErrGone = errors.New("the process has exited")
	// ErrUnavailable is a platform or kernel without PID-bound handles.
	ErrUnavailable = errors.New("no process handle on this system")
)

// ExitWatch reports when one process exits.
type ExitWatch interface {
	// Wait reports whether the process exited within the duration.
	Wait(time.Duration) bool
	Close() error
}

// PIDPoll waits for a PID to disappear, where the system offers no exit
// event. A zombie or a process that took the PID keeps it, so such a wait
// ends at its deadline and the exit stays unestablished.
type PIDPoll int

func (p PIDPoll) Wait(d time.Duration) bool {
	until := time.Now().Add(d)
	for !errors.Is(syscall.Kill(int(p), 0), syscall.ESRCH) {
		if time.Now().After(until) {
			return false
		}
		time.Sleep(25 * time.Millisecond)
	}
	return true
}
