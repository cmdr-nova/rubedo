package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/tui/localprompt"

	"pgregory.net/rapid"
)

func TestDirenvQuestionFollowsSessionSelection(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		workspace := rapid.SampledFrom([]string{"/project", "host:/project"}).Draw(rt, "workspace")
		local := workspace == "/project"
		session := &daemon.Session{ID: "s", Workspace: workspace}
		chat := newTestChatModel(t, session)
		chat.SetSize(80, 24)
		var probe localprompt.Result
		enabled := false
		for _, selected := range rapid.SliceOfN(rapid.Bool(), 1, 12).Draw(rt, "session snapshots") {
			cmd := chat.syncLocalPrompt(func(name string) bool { return selected && name == "direnv" })
			if (cmd != nil) != (local && selected && !enabled) {
				rt.Fatalf("unexpected status check changing from %v to %v", enabled, selected)
			}
			if cmd != nil {
				// A reply from before a disable and re-enable can still be in flight.
				chat.promptAnswered(probe)
				if chat.localPrompt.Pending() {
					rt.Fatal("accepted an obsolete status reply")
				}
				probe = chat.localPrompt.Request()
				probe.Envrc = "/project/.envrc"
			}
			chat.promptAnswered(probe)
			if chat.localPrompt.Pending() != (local && selected) {
				rt.Fatalf("question pending = %v with direnv selected = %v", chat.localPrompt.Pending(), selected)
			}
			enabled = selected
		}
	})
}
