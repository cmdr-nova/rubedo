package localdaemon

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/loginservice"
)

// A service manager reports only an exit status. A refusal is final, so the
// CLI shows what the daemon logged for this start, not an earlier start's
// lines or a generic failure.
func TestServiceRefusalCarriesThisStartsLog(t *testing.T) {
	home := t.TempDir()
	log := filepath.Join(home, "daemon.log")
	if err := os.WriteFile(log, []byte("an earlier start\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	progress := watchStartup(home)
	refusal := "This home was upgraded by a newer albedo (future); update albedo or restore a backup."
	file, err := os.OpenFile(log, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteString(refusal + "\n"); err != nil {
		t.Fatal(err)
	}
	file.Close()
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
