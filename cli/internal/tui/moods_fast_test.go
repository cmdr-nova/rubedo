// These client-side regressions catch fast-mode rendering and seed selection
// that daemon E2E cannot reach: the terminal chooses and draws its own face.
package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"github.com/charmbracelet/x/ansi"
)

func TestFastFramesUseFastPoolOnlyForActiveWork(t *testing.T) {
	active := []mood{moodPreparing, moodThinking, moodResponding, moodWorking}
	for _, phase := range active {
		for seed := int64(0); seed < 20; seed++ {
			got := phase.frame(seed, 0, true)
			found := false
			for _, a := range fastAnimations {
				if got == a[0] {
					found = true
					break
				}
			}
			if !found {
				t.Fatalf("%s fast frame %q is not in fast pool", phase, got)
			}
			if normal := phase.frame(seed, 0, false); normal == got {
				t.Fatalf("%s fast and normal pools overlap at seed %d", phase, seed)
			}
		}
	}
	for _, phase := range []mood{moodConnecting, moodCompacting, moodStopping} {
		for seed := int64(0); seed < 20; seed++ {
			if got, want := phase.frame(seed, 0, true), phase.frame(seed, 0, false); got != want {
				t.Fatalf("special mood %s changed: %q != %q", phase, got, want)
			}
		}
	}
}

// A width mismatch or a changed suffix makes the runner jump as its cloud grows.
func TestFastTrailsGrowWithoutMovingTheirRunner(t *testing.T) {
	for index, animation := range fastAnimations {
		body := strings.TrimSpace(animation[0])
		anchor := ansi.StringWidth(animation[0]) - ansi.StringWidth(body)
		previousCloud := -1
		for tick, frame := range animation {
			prefix, found := strings.CutSuffix(frame, body)
			if !found || ansi.StringWidth(prefix) != anchor {
				t.Fatalf("animation %d frame %d moved its runner: %q", index, tick, frame)
			}
			cloud := ansi.StringWidth(strings.TrimSpace(prefix))
			if cloud <= previousCloud {
				t.Fatalf("animation %d frame %d did not grow its cloud: %q", index, tick, frame)
			}
			previousCloud = cloud
		}
	}
}

func TestChatViewPassesItsFastFlagToFaceSelection(t *testing.T) {
	for _, fast := range []bool{false, true} {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "s", Fast: fast}
		chat := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		chat.Status.Running = true
		phase := daemon.PhasePreparing
		chat.Status.Phase = &phase
		chat.ProgressFrame = 0
		chat.moodSeed = 7
		want := moodPreparing.frame(chat.moodSeed, chat.ProgressFrame, fast)
		if got := ansi.Strip(chat.View()); !strings.Contains(got, want) {
			t.Fatalf("ChatModel.View fast=%v missing selected face %q: %s", fast, want, got)
		}
	}
}
