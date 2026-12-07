package localdaemon

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/property"
)

func TestSmallLogsKeepTheirBytesAndInode(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		home, err := os.MkdirTemp("", "daemon-log-small-*")
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.RemoveAll(home) }()
		path := filepath.Join(home, "daemon.log")
		data := rapid.SliceOfN(rapid.Byte(), 0, 1024).Draw(t, "log")
		if err = os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		before, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		opened, err := openDaemonLog(home)
		if err != nil {
			t.Fatal(err)
		}
		_ = opened.Close()
		after, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		kept, err := os.ReadFile(path) //nolint:gosec // G304: test temp dir path
		if err != nil {
			t.Fatal(err)
		}
		if string(data) != string(kept) || !os.SameFile(before, after) {
			t.Fatal("small log was rotated")
		}
		if _, err := os.Stat(path + ".1"); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("small log created an archive: %v", err)
		}
	})
}

func oversizedLog(t *testing.T, path string) *os.File {
	t.Helper()
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|os.O_APPEND, 0o600) //nolint:gosec // G304: test temp dir path
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = file.Close() })
	if err := file.Truncate(50 << 20); err != nil {
		t.Fatal(err)
	}
	if _, err := file.WriteString("\nnewest old line\n"); err != nil {
		t.Fatal(err)
	}
	return file
}

func TestRotationKeepsNewestLinesAndDoesNotTruncateOldAppenders(t *testing.T) {
	home := t.TempDir()
	path := filepath.Join(home, "daemon.log")
	old := oversizedLog(t, path)
	mark := MarkLogStart(home)
	current, err := openDaemonLog(home)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = old.WriteString("older daemon still appending\n"); err != nil {
		t.Fatal(err)
	}
	refusal := "this start refused its home"
	if _, err = current.WriteString(refusal + "\n"); err != nil {
		t.Fatal(err)
	}
	_ = current.Close()
	data, err := os.ReadFile(path) //nolint:gosec // G304: test temp dir path
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), "newest old line\n"+logBoundary) || !strings.HasSuffix(string(data), refusal+"\n") || strings.Contains(string(data), "still appending") {
		t.Fatalf("rotated log tail: %q", data[max(0, len(data)-300):])
	}
	archive, err := os.Stat(path + ".1")
	if err != nil || archive.Size() > daemonLogArchive || len(data) > daemonLogSeed+len(logBoundary)+len(refusal)+1 {
		t.Fatalf("unbounded rotation: %v", err)
	}
	progress := watchStartupFrom(home, mark)
	refused := progress.refusal(loginservice.ExitNewerStorage, home)
	if refused == nil || !strings.Contains(refused.Error(), refusal) || strings.Contains(refused.Error(), "newest old line") {
		t.Fatalf("lost this start's refusal: %v", refused)
	}
	// A later rotation replaces the archive, rather than adding another generation.
	oversizedLog(t, path)
	second, err := openDaemonLog(home)
	if err != nil {
		t.Fatal(err)
	}
	_ = second.Close()
	if _, err := os.Stat(path + ".2"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("extra log generation: %v", err)
	}
}

func TestServiceLogReopensInheritedAppendDescriptors(t *testing.T) {
	if home := os.Getenv("ALBEDO_LOG_TEST_HELPER"); home != "" {
		if err := PrepareDaemonLog(home); err != nil {
			t.Fatal(err)
		}
		_, _ = fmt.Fprintln(os.Stdout, "current stdout")
		_, _ = fmt.Fprintln(os.Stderr, "current stderr")
		return
	}
	home := t.TempDir()
	path := filepath.Join(home, "daemon.log")
	old := oversizedLog(t, path)
	child := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestServiceLogReopensInheritedAppendDescriptors$") //nolint:gosec // G204: re-executes current test binary
	child.Env = append(os.Environ(), "ALBEDO_LOG_TEST_HELPER="+home)
	child.Stdout, child.Stderr = old, old
	if err := child.Run(); err != nil {
		t.Fatal(err)
	}
	if _, err := old.WriteString("old descriptor\n"); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path) //nolint:gosec // G304: test temp dir path
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range []string{"current stdout\n", "current stderr\n"} {
		if !strings.Contains(string(data), line) {
			t.Fatalf("new daemon output missing: %q", data[max(0, len(data)-300):])
		}
	}
	if strings.Contains(string(data), "old descriptor") {
		t.Fatal("rotation kept the old inode")
	}
}
