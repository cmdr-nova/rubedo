package webui

import (
	"os"
	"path/filepath"
	"sync"
	"testing"
)

// Concurrent creators cannot be forced reliably through the CLI E2E runner.
func TestConcurrentLaunchKeyCreationPublishesOneCompletePrivateKey(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	const count = 16
	keys := make([]string, count)
	errs := make([]error, count)
	var wg sync.WaitGroup
	for i := range count {
		wg.Go(func() { keys[i], errs[i] = LaunchKey() })
	}
	wg.Wait()
	for i := range count {
		if errs[i] != nil || len(keys[i]) != 48 || keys[i] != keys[0] {
			t.Fatalf("creator %d: key %q, error %v", i, keys[i], errs[i])
		}
	}
	info, err := os.Stat(KeyPath())
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("key permissions: %v", info.Mode())
	}
	leftovers, err := filepath.Glob(filepath.Join(filepath.Dir(KeyPath()), ".web-key-*"))
	if err != nil || len(leftovers) != 0 {
		t.Fatalf("leftovers %v: %v", leftovers, err)
	}
}
