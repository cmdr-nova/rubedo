package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/property"

	"pgregory.net/rapid"
)

func TestDirenvQuestionFollowsSessionSelection(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		session := &daemon.Session{ID: "s", Workspace: "/project"}
		chat := newTestChatModel(t, session)
		chat.SetSize(80, 24)
		var probe ChatDirenvMsg
		enabled := false
		for _, selected := range rapid.SliceOfN(rapid.Bool(), 1, 12).Draw(rt, "session snapshots") {
			cmd := chat.setDirenvEnabled(selected)
			if (cmd != nil) != (selected && !enabled) {
				rt.Fatalf("unexpected status check changing from %v to %v", enabled, selected)
			}
			if cmd != nil {
				// A reply from before a disable and re-enable can still be in flight.
				chat.direnvAnswered(probe)
				if chat.direnvAsk != "" {
					rt.Fatal("accepted an obsolete status reply")
				}
				probe = chat.direnvRequest()
				probe.Envrc = "/project/.envrc"
			}
			chat.direnvAnswered(probe)
			if (chat.direnvAsk != "") != selected {
				rt.Fatalf("question %q with direnv selected = %v", chat.direnvAsk, selected)
			}
			enabled = selected
		}
	})
}
