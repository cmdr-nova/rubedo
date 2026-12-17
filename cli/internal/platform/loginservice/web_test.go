package loginservice

import (
	"strings"
	"testing"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// A restart skips the check of the program systemd has loaded only when
// systemd says it holds no definition. A reply without LoadState, with an
// empty one, or with any other state must not count as unloaded: the
// restart would then start whatever the manager has loaded unchecked.
func TestOnlyAnUnloadedStateSkipsTheLoadedProgram(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		state := rapid.SampledFrom([]string{"loaded", "not-found", "stub", "masked", "merged", "bad-setting", "error", "", "unknown"}).Draw(t, "state")
		reported := rapid.Bool().Draw(t, "reported")
		reload := rapid.SampledFrom([]string{"yes", "no", ""}).Draw(t, "reload")
		var lines []string
		if reload != "" {
			lines = append(lines, "NeedDaemonReload="+reload)
		}
		if reported {
			lines = append(lines, "LoadState="+state)
		}
		if len(lines) == 2 && rapid.Bool().Draw(t, "reversed") {
			lines[0], lines[1] = lines[1], lines[0]
		}
		stale, loaded, err := loadedState(strings.Join(lines, "\n") + "\n")
		known := reported && (state == "loaded" || state == "not-found" || state == "stub")
		if known != (err == nil) {
			t.Fatalf("state %q reported %v: error %v", state, reported, err)
		}
		if err != nil {
			return
		}
		if loaded != (state == "loaded") || stale != (reload == "yes") {
			t.Fatalf("state %q reload %q: stale %v loaded %v", state, reload, stale, loaded)
		}
	})
}
