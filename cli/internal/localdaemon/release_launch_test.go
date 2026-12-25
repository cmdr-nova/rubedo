package localdaemon

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestReleaseLaunchFence(t *testing.T) {
	home := t.TempDir()
	marker := filepath.Join(home, "release-launch-blocked")
	initial, acquireErr := acquireLauncher(t.Context(), home)
	if acquireErr != nil {
		t.Fatal(acquireErr)
	}
	if err := initial.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(marker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if lock, err := LockLauncher(t.Context(), home); err == nil {
		_ = lock.Close()
		t.Fatal("maintenance marker allowed managed launch")
	} else if !strings.Contains(err.Error(), "release maintenance") {
		t.Fatal(err)
	}
	if err := os.Remove(marker); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(home, "missing"), marker); err != nil {
		t.Fatal(err)
	}
	if err := checkReleaseLaunch(home); err == nil {
		t.Fatal("dangling marker opened maintenance fence")
	}
	if err := os.Remove(marker); err != nil {
		t.Fatal(err)
	}
	lock, err := acquireLauncher(t.Context(), home)
	if err != nil {
		t.Fatal(err)
	}
	_ = lock.Close()
}
