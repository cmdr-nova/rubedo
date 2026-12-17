package localdaemon

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/platform/loginservice"
)

// A service manager reports only an exit status. A refusal is final, so the
// CLI shows what the daemon logged for this start: not an earlier start's
// lines, and not without the lines a fast refusal wrote before the start
// command returned and the wait began.
func TestServiceRefusalCarriesThisStartsLog(t *testing.T) {
	home := t.TempDir()
	log := filepath.Join(home, "daemon.log")
	if err := os.WriteFile(log, []byte("an earlier start\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	mark := MarkLogStart(home)
	// The daemon refuses and exits while the start command is still running.
	refusal := "This home was upgraded by a newer albedo (future); update albedo or restore a backup."
	root, err := os.OpenRoot(home)
	if err != nil {
		t.Fatal(err)
	}
	file, err := root.OpenFile("daemon.log", os.O_APPEND|os.O_WRONLY, 0o600)
	_ = root.Close()
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteString(refusal + "\n"); err != nil {
		t.Fatal(err)
	}
	_ = file.Close()
	// Only now does the wait begin.
	progress := watchStartupFrom(home, mark)
	// stalled() advances its own size; the refusal keeps the start's offset.
	progress.stalled()

	err = progress.refusal(loginservice.ExitNewerStorage, home)
	var local *LocalError
	if !errors.As(err, &local) || local.Kind != StartupFailed {
		t.Fatalf("refusal: %v", err)
	}
	if !strings.Contains(err.Error(), refusal) || strings.Contains(err.Error(), "an earlier start") {
		t.Fatalf("refusal does not carry exactly this start's log: %v", err)
	}
	if progress.refusal(1, home) != nil {
		t.Fatal("an ordinary failure was reported as a refusal")
	}
}
