//go:build !linux && !darwin && !dragonfly && !freebsd && !netbsd && !openbsd

package processwatch

// WatchExit has no exit event on this system, so a stop waits for the PID to
// disappear (pidPoll).
func WatchExit(int) (ExitWatch, error) { return nil, ErrUnavailable }
