// The persona picker over the catalogue it asked for: replies and choices
// from a picker opened earlier must not reach the one on screen, and an
// unavailable or absent catalogue must not strand the person.
package tui

import (
	"net/http"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

func personaCatalogFixture() []daemon.Persona {
	return []daemon.Persona{{ID: "reviewer", Name: "Careful Reviewer", Revision: 1}, {ID: "scribe", Name: "Scribe", Revision: 1}}
}

func TestPersonaPickerTakesOnlyItsCurrentCatalogAndChoice(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := newPersonaPickerShot(100, 30)
		gens := []int{m.personaPickerGen()}
		reopenings := rapid.IntRange(1, 3).Draw(t, "reopenings")
		for range reopenings {
			// A choice the previous picker queued arrives while the new one loads.
			if cmd := m.Client.Dispatch(personaSelectedMsg{ID: "reviewer", Gen: gens[len(gens)-1]}); cmd != nil {
				t.Fatal("a choice reached a picker still loading")
			}
			if cancel := m.Client.Dispatch(tea.KeyPressMsg{Code: tea.KeyEscape}); cancel != nil {
				m.Client.Dispatch(cancel())
			}
			m.Client.Dispatch(PickerSelectMsg{ID: "new"})
			gens = append(gens, m.personaPickerGen())
		}
		current := gens[len(gens)-1]
		stale := gens[:len(gens)-1]
		for _, gen := range stale {
			if rapid.Bool().Draw(t, "stale catalogue arrives") {
				m.Client.Dispatch(personasLoadedMsg{Gen: gen, Personas: personaCatalogFixture()})
			}
		}
		if m.State != AppStatePersonaPicker || !m.personaLoading {
			t.Fatalf("an old catalogue settled the current picker: state %v loading %v", m.State, m.personaLoading)
		}
		m.Client.Dispatch(personasLoadedMsg{Gen: current, Personas: personaCatalogFixture()})
		if m.personaLoading {
			t.Fatal("the current catalogue did not load")
		}
		old := rapid.SampledFrom(stale).Draw(t, "old choice")
		if cmd := m.Client.Dispatch(personaSelectedMsg{ID: "reviewer", Gen: old}); cmd != nil || m.State != AppStatePersonaPicker {
			t.Fatal("a choice from an earlier picker started a session")
		}
		if cmd := m.Client.Dispatch(personaSelectedMsg{ID: "reviewer", Gen: current}); cmd == nil || m.State == AppStatePersonaPicker {
			t.Fatal("the current choice did not start a session")
		}
	})
}

// A catalogue that cannot be read leaves the picker for the screen it came
// from, so a session list or chat stays usable.
func TestPersonaCatalogFailureLeavesThePicker(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		forSession := rapid.Bool().Draw(t, "for session")
		var m *Workspace
		if forSession {
			m = sessionPersonaPickerShot(100, 30)
		} else {
			m = newPersonaPickerShot(100, 30)
		}
		m.Client.Dispatch(personasLoadedMsg{Gen: m.personaPickerGen(), ForSession: forSession, Err: &daemon.APIError{StatusCode: http.StatusServiceUnavailable}})
		want := AppStateSessionPicker
		if forSession {
			want = AppStateChat
		}
		if m.State != want || m.personaLoading {
			t.Fatalf("state %v loading %v after a failed catalogue, want %v", m.State, m.personaLoading, want)
		}
	})
}

// A daemon without the personas extension answers 404: that is an empty
// catalogue, so New creates an ordinary session. Any other refusal is an
// error the picker reports.
func TestPersonaCatalogAbsenceIsEmptyAndOtherRefusalsAreErrors(t *testing.T) {
	for _, tc := range []struct {
		status int
		failed bool
	}{{http.StatusNotFound, false}, {http.StatusServiceUnavailable, true}} {
		conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
			testwire.WriteProblem(w, tc.status, "catalog_unavailable", "persona catalogue unavailable")
		})
		msg, ok := listPersonasCmd(conn, "/work", 7, false)().(personasLoadedMsg)
		if !ok || (msg.Err != nil) != tc.failed || len(msg.Personas) != 0 || msg.Gen != 7 {
			t.Fatalf("status %d answered %+v", tc.status, msg)
		}
	}
	m := newPersonaPickerShot(100, 30)
	m.Client.Dispatch(personasLoadedMsg{Gen: m.personaPickerGen()})
	if m.State == AppStatePersonaPicker || m.personaLoading {
		t.Fatalf("an empty catalogue kept the picker open: state %v", m.State)
	}
}

// Typing filters the session picker; only ctrl+o turns persona defaults on
// and off.
func TestPersonaPickerDefaultsToggleIsOnlyCtrlO(t *testing.T) {
	m := sessionPersonaPickerShot(100, 30)
	loadPersonaPickerShot(m)
	m.Client.Dispatch(tea.KeyPressMsg{Code: 'd', Text: "d"})
	if m.personaDefaults || m.PersonaPicker.SearchInput.Value() != "d" {
		t.Fatalf("d set defaults %v and filter %q", m.personaDefaults, m.PersonaPicker.SearchInput.Value())
	}
	m.Client.Dispatch(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
	if !m.personaDefaults {
		t.Fatal("ctrl+o did not turn defaults on")
	}
	m.Client.Dispatch(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
	if m.personaDefaults {
		t.Fatal("ctrl+o did not turn defaults off")
	}
}
