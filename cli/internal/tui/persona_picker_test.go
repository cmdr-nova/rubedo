package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/property"
	"albedo/cli/internal/tui/chrome"
	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

func TestPersonaPickerUsesClientFooter(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(20, 160).Draw(t, "width")
		m := Workspace{
			Width: width, personaLoading: rapid.Bool().Draw(t, "loading"),
			PersonaPicker: PickerModel{Width: width, Height: 10},
		}
		calls := 0
		frame := m.personaPickerView(func(w int, hints []chrome.Hint, _ string, _ bool) string {
			calls++
			if w != width {
				t.Fatalf("footer width %d, want %d", w, width)
			}
			cancel := false
			for _, hint := range hints {
				cancel = cancel || hint.Key == "esc"
			}
			if !cancel {
				t.Fatal("client did not receive the cancel shortcut")
			}
			return "client-rendered-footer"
		})
		if calls != 1 || !strings.HasSuffix(frame, "client-rendered-footer") {
			t.Fatalf("rendered footer %d times in %q", calls, frame)
		}
	})
}

func TestPersonaPickerShortcuts(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := newPersonaPickerShot(rapid.IntRange(40, 160).Draw(t, "width"), 24)
		m.personaLoading = rapid.Bool().Draw(t, "loading")
		m.Client.Update(tea.KeyPressMsg{Code: tea.KeyF1})
		if !strings.Contains(m.Client.View().Content, "cancel") {
			t.Fatal("persona cancel action missing from shortcuts")
		}
	})
}
