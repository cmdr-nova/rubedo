//go:build unix

package localdaemon

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

// detach starts the daemon in its own session so closing the launching
// terminal (SIGHUP to its process group) does not take the daemon down.
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}

// passFileLimit gives the daemon the open-file limit this process runs with.
// Go raises its own soft limit at startup but starts children with the
// original one, 256 on macOS: too few for a daemon holding client
// connections, kernels and databases. Setting the limit explicitly, even to
// the value it already has, makes every later child inherit it.
func passFileLimit() {
	var limit syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit) == nil {
		_ = syscall.Setrlimit(syscall.RLIMIT_NOFILE, &limit)
	}
}

// SQLite's unix VFS locks the 512 bytes at this offset of a database file.
const sqliteLockOffset = 0x40000000

// ownsHome reports whether pid holds the exclusive SQLite lock the daemon
// keeps on home's daemon.lock. The OS drops that lock when its holder dies,
// so a process that reuses the pid never holds it. A lock that cannot be
// read, or whose holder is in another pid namespace (pid 0), counts as held.
func ownsHome(home string, pid int) bool {
	//nolint:gosec // G304: opens daemon.lock in configured Albedo home directory
	file, err := os.Open(filepath.Join(home, "daemon.lock"))
	if errors.Is(err, os.ErrNotExist) {
		return false
	}
	if err != nil {
		return true
	}
	defer func() { _ = file.Close() }()
	lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset, Len: 512}
	if syscall.FcntlFlock(file.Fd(), syscall.F_GETLK, &lock) != nil {
		return true
	}
	return lock.Type != syscall.F_UNLCK && (lock.Pid == 0 || int(lock.Pid) == pid)
}

// recordedDaemonGone reports whether the daemon a record names has exited: no
// process has its pid and nothing holds the home's lock. A live daemon in
// another pid namespace still holds the lock.
func recordedDaemonGone(home string, pid int) bool {
	return errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) && !HomeHeld(home)
}

func HomeHeld(home string) bool {
	//nolint:gosec // G304: opens daemon.lock in configured Albedo home directory
	file, err := os.Open(filepath.Join(home, "daemon.lock"))
	if errors.Is(err, os.ErrNotExist) {
		return false
	}
	if err != nil {
		return true
	}
	defer func() { _ = file.Close() }()
	lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset, Len: 512}
	if syscall.FcntlFlock(file.Fd(), syscall.F_GETLK, &lock) != nil {
		return true
	}
	return lock.Type != syscall.F_UNLCK
}

func tryLauncherLock(file *os.File) (bool, error) {
	err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
		return false, nil
	}
	return err == nil, err
}

// endpointGone reports whether the daemon refused the connection or closed it
// under the probe, as a draining daemon does: mid-write (EPIPE), or a keep-alive
// it closed under a retried probe, which net/http reports with its unexported
// errServerClosedIdle, recognisable only by its text.
func endpointGone(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EPIPE) || errors.Is(err, io.EOF) ||
		err != nil && strings.Contains(err.Error(), "http: server closed idle connection")
}
