package localdaemon

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// Rotate only between daemon lifetimes, so offsets taken during a run stay valid.
const daemonLogLimit = 32 << 20
const daemonLogArchive = 8 << 20
const daemonLogSeed = 1 << 20
const logBoundary = "\n--- daemon.log rotated: previous tail above; new daemon below ---\n"

func openDaemonLog(home string) (*os.File, error) {
	lock, err := lockDaemonLog(home)
	if err != nil {
		return nil, err
	}
	defer func() { _ = lock.Close() }()
	path := filepath.Join(home, "daemon.log")
	//nolint:gosec // G304: opens daemon.log in configured Albedo home directory
	old, err := os.Open(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if err == nil {
		defer func() { _ = old.Close() }()
		info, err := old.Stat()
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("daemon log is not a regular file: %s", path)
		}
		if info.Size() > daemonLogLimit {
			// Replacing, not truncating, leaves older append descriptors usable.
			tail := make([]byte, daemonLogArchive)
			n, err := old.ReadAt(tail, info.Size()-daemonLogArchive)
			if err != nil && err != io.EOF {
				return nil, err
			}
			tail = completeLogTail(tail[:n])
			if err := replaceLog(path+".1", tail); err != nil {
				return nil, err
			}
			seed := tail
			if len(seed) > daemonLogSeed {
				seed = completeLogTail(seed[len(seed)-daemonLogSeed:])
			}
			seed = append(seed, logBoundary...)
			if err := replaceLog(path, seed); err != nil {
				return nil, err
			}
		}
	}
	//nolint:gosec // G304: opens daemon.log in configured Albedo home directory
	return os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
}

func completeLogTail(tail []byte) []byte {
	if _, rest, found := bytes.Cut(tail, []byte{'\n'}); found {
		return rest
	}
	return nil
}

func replaceLog(path string, data []byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".daemon-log-*")
	if err != nil {
		return err
	}
	defer func() {
		//nolint:gosec // G703: removes temp file created by os.CreateTemp in daemon log directory
		_ = os.Remove(file.Name())
	}()
	_, written := file.Write(data)
	closed := file.Close()
	if written != nil {
		return written
	}
	if closed != nil {
		return closed
	}
	//nolint:gosec // G703: atomically rotates daemon.log in configured Albedo home directory
	return os.Rename(file.Name(), path)
}

// rotatedLogStart skips the copied tail after a startup rotated the log.
func rotatedLogStart(path string) int64 {
	//nolint:gosec // G304: reads daemon.log in configured Albedo home directory
	file, err := os.Open(path)
	if err != nil {
		return 0
	}
	defer func() { _ = file.Close() }()
	data, _ := io.ReadAll(io.LimitReader(file, daemonLogSeed+int64(len(logBoundary))))
	if boundary := bytes.LastIndex(data, []byte(logBoundary)); boundary >= 0 {
		return int64(boundary + len(logBoundary))
	}
	return 0
}
