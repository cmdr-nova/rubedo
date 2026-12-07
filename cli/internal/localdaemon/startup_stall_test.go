package localdaemon

import (
	"os"
	"testing"
	"time"

	"pgregory.net/rapid"

	"albedo/cli/internal/property"
)

// TestStartupStallsOnlyAfterTheIdleBudget replays generated startup timelines
// on a fake clock: steps of up to twenty seconds, some of which grow the daemon's
// log. A launcher reports a stall only once the log has not grown for the idle
// budget, so a slow migration that keeps logging is never cut off, and it
// reports one at the first check a check interval and a step after the budget,
// so a hung daemon is not waited on forever.
func TestStartupStallsOnlyAfterTheIdleBudget(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		file, err := os.CreateTemp("", "albedo-stall-*.log")
		if err != nil {
			t.Fatal(err)
		}
		log := file.Name()
		_, _ = file.WriteString("boot\n")
		_ = file.Close()
		defer func() { _ = os.Remove(log) }()
		now := time.Unix(1_000_000, 0)
		progress := startupProgress{logPath: log, logSize: 5, lastProgress: now, now: func() time.Time { return now }}
		lastGrowth, lastCheck := now, time.Time{}
		const maxStep = 20 * time.Second
		for range rapid.IntRange(1, 60).Draw(t, "steps") {
			now = now.Add(rapid.SampledFrom([]time.Duration{0, 100 * time.Millisecond, 249 * time.Millisecond, time.Second, 5 * time.Second, maxStep, maxStep}).Draw(t, "step"))
			if rapid.IntRange(0, 4).Draw(t, "grow") == 0 {
				file, err := os.OpenFile(log, os.O_APPEND|os.O_WRONLY, 0) //nolint:gosec // G304: test temp file path
				if err != nil {
					t.Fatal(err)
				}
				_, _ = file.WriteString("startup: progress\n")
				_ = file.Close()
				lastGrowth = now
			}
			idle := now.Sub(lastGrowth)
			// A call within 250ms of the last check answers false
			// unchecked; callers stop at the first stall.
			checks := now.Sub(lastCheck) >= 250*time.Millisecond
			if checks {
				lastCheck = now
			}
			stalled := progress.stalled()
			if stalled && idle < startupIdleTimeout {
				t.Fatalf("stalled %v after the log last grew", idle)
			}
			if checks && !stalled && idle >= startupIdleTimeout+250*time.Millisecond+maxStep {
				t.Fatalf("not stalled %v after the log last grew", idle)
			}
		}
	})
}
