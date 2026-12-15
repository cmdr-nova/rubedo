// Package testutil provides shared Go test helpers.
package testutil

import "os"

type fileTest interface {
	Helper()
	Fatal(args ...any)
}

// ReadFile returns the contents of a required test file.
func ReadFile(t fileTest, path string) []byte {
	t.Helper()
	data, err := os.ReadFile(path) //nolint:gosec // G304: reads a fixture or output selected by the test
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
