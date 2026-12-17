package daemon

import (
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// A catalogue persona is the session's current one only when a prompt source
// keeps its ID, revision, and workspace. Two personas may share a display
// name, so the name never decides.
func TestHasPromptSourceMatchesIdentityNotName(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		ids := rapid.SampledFrom([]string{"reviewer", "other-reviewer"})
		names := rapid.SampledFrom([]string{"Careful Reviewer", "Scribe"})
		workspaces := rapid.SampledFrom([]string{"", "/work"})
		revisions := rapid.Int64Range(1, 2)
		persona := Persona{ID: ids.Draw(t, "id"), Name: names.Draw(t, "name"), Revision: revisions.Draw(t, "revision"), Workspace: workspaces.Draw(t, "workspace")}
		var sources []protocol.PromptSource
		want := false
		for range rapid.IntRange(0, 3).Draw(t, "sources") {
			id, revision, workspace := ids.Draw(t, "source id"), revisions.Draw(t, "source revision"), workspaces.Draw(t, "source workspace")
			source := protocol.PromptSource{Name: names.Draw(t, "source name"), Path: "/p.md", ID: &id, Revision: &revision}
			if workspace != "" || rapid.Bool().Draw(t, "explicit global") {
				source.Workspace = &workspace
			}
			if rapid.Bool().Draw(t, "unidentified") {
				source.ID = nil
			} else if id == persona.ID && revision == persona.Revision && workspace == persona.Workspace {
				want = true
			}
			sources = append(sources, source)
		}
		session := Session{}
		if len(sources) > 0 || rapid.Bool().Draw(t, "metadata") {
			session.Prompts = &protocol.PromptMetadata{Sources: sources}
		}
		if got := session.HasPromptSource(persona); got != want {
			t.Fatalf("HasPromptSource = %v for %+v among %+v", got, persona, sources)
		}
	})
}
