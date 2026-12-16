// Package testutil provides shared Go test helpers.
package testutil

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
)

type fileTest interface {
	Helper()
	Fatal(args ...any)
}

// ReadOptional returns the contents of a test file without failing on missing files.
func ReadOptional(path string) ([]byte, error) {
	file, err := os.DirFS(filepath.Dir(path)).Open(filepath.Base(path))
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	return io.ReadAll(file)
}

// ReadFile returns the contents of a required test file.
func ReadFile(t fileTest, path string) []byte {
	t.Helper()
	data, err := ReadOptional(path)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// WriteExecutable installs a test helper script with owner-only permissions.
func WriteExecutable(t fileTest, path, script string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil { //nolint:gosec // G306: the test starts this script as a subprocess
		t.Fatal(err)
	}
}

// Command builds a subprocess command for test fixtures and harnesses.
func Command(ctx context.Context, name string, args ...string) *exec.Cmd {
	//nolint:gosec // G204: test harness/fixture subprocess execution
	return exec.CommandContext(ctx, name, args...)
}

// ReexecTest builds a command that re-executes the current test binary running pattern.
func ReexecTest(ctx context.Context, t fileTest, pattern string, env ...string) *exec.Cmd {
	t.Helper()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := Command(ctx, executable, "-test.run="+pattern)
	cmd.Env = append(os.Environ(), env...)
	return cmd
}
