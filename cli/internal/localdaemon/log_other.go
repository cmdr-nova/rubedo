//go:build !unix

package localdaemon

import (
	"os"
	"path/filepath"
)

func PrepareDaemonLog(string) error { return nil }

func lockDaemonLog(home string) (*os.File, error) {
	return os.OpenFile(filepath.Join(home, "daemon-log.lock"), os.O_CREATE|os.O_RDWR, 0o600)
}
