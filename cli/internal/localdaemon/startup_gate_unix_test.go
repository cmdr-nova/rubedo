//go:build unix

package localdaemon

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// The gate keeps a startup helper from outliving its test or writing into a
// home the test is removing. A Launch cancelled early can return before or
// after it starts the helper, so the test cannot know whether one is coming.
// Each helper holds the gate's lock shared for its whole life and checks that
// the gate is open before it writes anything. When the test ends it raises
// stop, which every helper polls and exits on, waits until it holds the lock
// exclusively, and closes the gate; a helper that starts later finds it
// closed and exits without a write.

// helperGate is the lock a helper holds; a finalizer must not close it.
var helperGate *os.File

// openHelperGate prepares the gate in its own directory, made before home so
// that it is removed after it, and closes the gate when the test ends.
func openHelperGate(t *testing.T) {
	t.Helper()
	dir := t.TempDir()
	for _, name := range []string{"lock", "stop"} {
		if err := os.WriteFile(filepath.Join(dir, name), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("ALBEDO_STARTUP_TEST_GATE", dir)
	t.Cleanup(func() { closeHelperGate(t, dir) })
}

func closeHelperGate(t *testing.T, dir string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, "stop"), []byte("stop"), 0o600); err != nil {
		t.Error(err)
		return
	}
	file, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_RDWR, 0) //nolint:gosec // G304: test temp dir gate lock
	if err != nil {
		t.Error(err)
		return
	}
	defer func() { _ = file.Close() }()
	deadline := time.Now().Add(10 * time.Second)
	for syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		if time.Now().After(deadline) {
			t.Error("a startup helper outlived its test")
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	if _, err := file.WriteString("closed"); err != nil {
		t.Error(err)
	}
	_ = syscall.Flock(int(file.Fd()), syscall.LOCK_UN)
}

// enterHelperGate is a helper's first act: it waits out a closing test, exits
// if the gate is closed, and then exits whenever its test raises stop.
func enterHelperGate() {
	dir := os.Getenv("ALBEDO_STARTUP_TEST_GATE")
	if dir == "" {
		return
	}
	file, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_RDWR, 0) //nolint:gosec // G304: test helper gate lock from test env
	if err != nil || syscall.Flock(int(file.Fd()), syscall.LOCK_SH) != nil {
		os.Exit(0)
	}
	if info, err := file.Stat(); err != nil || info.Size() > 0 {
		os.Exit(0)
	}
	helperGate = file
	stop := filepath.Join(dir, "stop")
	go func() {
		for {
			if info, err := os.Stat(stop); err != nil || info.Size() > 0 { //nolint:gosec // G703: test helper stop file from test env
				os.Exit(0)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}()
}
