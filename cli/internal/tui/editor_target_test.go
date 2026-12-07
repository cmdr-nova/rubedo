package tui

import (
	"os"
	"path/filepath"
	"testing"
)

func TestFileTargetBetweenTwoFiles(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"a", "b"} {
		if err := os.WriteFile(filepath.Join(dir, name), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if target, ok := fileTargetAt("a b", 1, dir); ok {
		t.Fatalf("click on space opened %q", target.Path)
	}
}
