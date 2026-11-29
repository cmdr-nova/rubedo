//go:build !linux && !darwin && !dragonfly && !freebsd && !netbsd && !openbsd

package cli

// watchExit has no exit event on this system, so a stop waits for the PID to
// disappear (pidPoll).
func watchExit(int) (exitWatch, error) { return nil, errNoProcessHandle }
