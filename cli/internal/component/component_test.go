//go:build unix

package component

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// A partial installation fails locally with the shell's exit codes, 127 for a
// missing companion and 126 for one it cannot run, even when PATH holds a
// runnable copy from another installation.
func TestCompanionResolvesOnlyBesideItsInstallation(t *testing.T) {
	installation, other := t.TempDir(), t.TempDir()
	if err := os.WriteFile(filepath.Join(other, "albedo-web"), []byte("#!/bin/sh\n"), 0o700); err != nil { //nolint:gosec // executable fixture
		t.Fatal(err)
	}
	t.Setenv("PATH", other)
	self := filepath.Join(installation, "albedo")
	companion := filepath.Join(installation, "albedo-web")

	_, err := beside(self, "web")
	if ExitCode(err) != 127 || !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("missing companion: exit %d, %v", ExitCode(err), err)
	}
	if err := os.WriteFile(companion, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := beside(self, "web"); ExitCode(err) != 126 {
		t.Fatalf("companion it cannot run: exit %d, %v", ExitCode(err), err)
	}
	if err := os.Chmod(companion, 0o700); err != nil { //nolint:gosec // executable fixture
		t.Fatal(err)
	}
	if path, err := beside(self, "web"); err != nil || path != companion {
		t.Fatalf("runnable companion: %q, %v", path, err)
	}
}
