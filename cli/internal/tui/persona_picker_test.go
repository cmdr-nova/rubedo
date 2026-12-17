package tui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/tui/chrome"
)

func TestPersonaPickerUsesClientFooter(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(20, 160).Draw(t, "width")
		m := Workspace{
			Width: width, personaLoading: rapid.Bool().Draw(t, "loading"),
			PersonaPicker:     PickerModel{Width: width, Height: 10},
			personaForSession: rapid.Bool().Draw(t, "session"),
			personaDefaults:   rapid.Bool().Draw(t, "defaults"),
			personaChanging:   rapid.Bool().Draw(t, "changing"),
		}
		calls := 0
		frame := m.personaPickerView(func(w int, hints []chrome.Hint, _ string, _ bool) string {
			calls++
			if w != width {
				t.Fatalf("footer width %d, want %d", w, width)
			}
			keys := make(map[string]bool)
			for _, hint := range hints {
				keys[hint.Key] = true
			}
			if keys["ctrl+c"] != m.personaChanging || keys["esc"] == m.personaChanging {
				t.Fatal("incorrect pending/cancel shortcuts")
			}
			if want := m.personaForSession && !m.personaChanging && !m.personaLoading; keys["ctrl+o"] != want {
				t.Fatal("defaults toggle missing or exposed while pending")
			}
			return "client-rendered-footer"
		})
		if calls != 1 || !strings.HasSuffix(frame, "client-rendered-footer") {
			t.Fatalf("rendered footer %d times in %q", calls, frame)
		}
		if m.personaForSession && !m.personaLoading && !m.personaChanging {
			defaults := "off"
			if m.personaDefaults {
				defaults = "on"
			}
			if !strings.Contains(m.personaPickerView(chrome.FooterLine), "defaults: "+defaults) {
				t.Fatal("compact footer hid the defaults selection")
			}
		}
	})
}

func TestPersonaPickerShortcuts(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := newPersonaPickerShot(rapid.IntRange(40, 160).Draw(t, "width"), 24)
		m.personaLoading = rapid.Bool().Draw(t, "loading")
		m.personaForSession = rapid.Bool().Draw(t, "session")
		m.personaChanging = rapid.Bool().Draw(t, "changing")
		m.Client.Update(tea.KeyPressMsg{Code: tea.KeyF1})
		frame := m.Client.View().Content
		want := "cancel"
		if m.personaChanging {
			want = "quit"
		}
		if !strings.Contains(frame, want) {
			t.Fatalf("persona %s action missing from shortcuts", want)
		}
		if m.personaForSession && !m.personaLoading && !m.personaChanging && !strings.Contains(frame, "ctrl+o") {
			t.Fatal("persona defaults action missing from shortcuts")
		}
	})
}
