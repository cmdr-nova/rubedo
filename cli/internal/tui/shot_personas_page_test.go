package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"
)

func personaPageShot(width, height int) PersonasPageModel {
	m := NewPersonasPageModel(nil, "/Users/dawn/proj/albedo")
	m.SetSize(width, height)
	m.Loading, m.Loaded = false, true
	m.setItems([]daemon.Persona{
		{ID: "reviewer", Name: "Careful reviewer", Description: "Find risks and edge cases before changing code.", Workspace: m.Workspace, Revision: 3},
		{ID: "scribe", Name: "Release scribe", Description: "Small, legible release notes.", Revision: 1},
	})
	return m
}

func personaDraftShot(width, height int) PersonasPageModel {
	m := personaPageShot(width, height)
	m.Draft = &personaDraft{
		Definition: daemon.PersonaDefinition{ID: "reviewer", Name: "Careful reviewer", Workspace: m.Workspace, Revision: 3},
		Readable:   true,
		ETag:       "observed", Path: "/tmp/albedo-persona-example/reviewer.md",
		Text: "---\nname: Careful reviewer\ndescription: Find risks and edge cases\nmodel: null\neffort: null\nincludes:\n  - ../persona-blocks/coding.md\n---\nRead the surrounding code.\n\nExplain tradeoffs and check your work.",
	}
	return m
}

func init() {
	tuishots.Register("personas-page",
		tuishots.State{Name: "catalog", View: func(w, h int) string { m := personaPageShot(w, h); return m.View() }},
		tuishots.State{Name: "filtered", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.input.SetValue("scribe")
			m.refilter("")
			return m.View()
		}},
		tuishots.State{Name: "no-matches", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.input.SetValue("unicorn")
			m.refilter("")
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string { m := personaPageShot(w, h); m.setItems(nil); return m.View() }},
		tuishots.State{Name: "loading", View: func(w, h int) string { m := personaPageShot(w, h); m.Loading, m.Loaded = true, false; return m.View() }},
		tuishots.State{Name: "load-error", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.Loaded = false
			m.Error = "Could not reach the persona catalog."
			return m.View()
		}},
		tuishots.State{Name: "opening-editor", View: func(w, h int) string { m := personaPageShot(w, h); m.Opening = true; return m.View() }},
		tuishots.State{Name: "draft", View: func(w, h int) string { m := personaDraftShot(w, h); return m.View() }},
		tuishots.State{Name: "saving", View: func(w, h int) string { m := personaDraftShot(w, h); m.Saving = true; return m.View() }},
		tuishots.State{Name: "save-error", View: func(w, h int) string {
			m := personaDraftShot(w, h)
			m.Error = "Persona changed since you opened it. Your draft is retained."
			return m.View()
		}},
		tuishots.State{Name: "discard", View: func(w, h int) string {
			m := personaDraftShot(w, h)
			m.confirm.Ask("discard", "", "discard draft", "Discard this unsaved persona draft? The catalog stays unchanged.")
			return m.View()
		}},
		tuishots.State{Name: "saved", View: func(w, h int) string {
			m := personaPageShot(w, h)
			m.Notice = "Saved reviewer · revision 4. Existing sessions keep their pinned version."
			return m.View()
		}},
	)
}
