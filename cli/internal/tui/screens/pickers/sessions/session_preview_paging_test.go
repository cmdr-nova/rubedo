package sessions

import (
	"fmt"
	"strconv"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
)

// The top visible message stays put across a prepend, including when the
// newest page did not fill the pane. A discarded request cannot replace it.
func TestPreviewWheelPagesWithoutMovingTheReader(t *testing.T) {
	property.Check(t, func(p *rapid.T) {
		height := rapid.IntRange(5, 30).Draw(p, "height")
		newest := rapid.IntRange(1, 12).Draw(p, "newest")
		events := make([]daemon.StreamEvent, 24)
		for i := range events {
			events[i] = daemon.StreamEvent{Type: daemon.EventUser, Text: fmt.Sprintf("message %02d", i), EntryID: strconv.Itoa(i), Position: 1, Replayed: true}
		}
		m := sessionsModel(120, 36, nil)
		m.ForgetPreview("live")
		m.Fetch = func(_, older string) (*daemon.HistoryPage, error) {
			if older == "" {
				return &daemon.HistoryPage{Events: events[24-newest:], More: true, Before: 1, Older: "earlier parts"}, nil
			}
			if older != "earlier parts" {
				p.Fatalf("older cursor %q", older)
			}
			return &daemon.HistoryPage{Events: events[:24-newest], Before: 1}, nil
		}
		s, _ := m.session("live")
		late := m.fetchPreview(s.ID)()
		m.ForgetPreview(s.ID)
		newPage := m.fetchPreview(s.ID)
		m, _ = m.Update(late)
		if !m.previews[s.ID].loading {
			p.Fatal("accepted invalidated request")
		}
		m, _ = m.Update(newPage())
		m.View()
		view := func() string { return strings.Join(m.transcript(s, 36, height), "\n") }
		view()
		wheel := tea.MouseWheelMsg{Button: tea.MouseWheelUp, X: m.detailBounds.Min.X, Y: m.detailBounds.Min.Y}
		var get tea.Cmd
		for i := 0; i < 100 && get == nil; i++ {
			m, get = m.Update(wheel)
		}
		if get == nil {
			p.Fatal("scrolling to the start did not request history")
		}
		before := view()
		m, duplicate := m.Update(wheel)
		if duplicate != nil {
			p.Fatal("duplicate request while pending")
		}
		m, _ = m.Update(get())
		// Adjacent user entries share their speaker label after the
		// pages join. Compare the screen positions of their actual text.
		messageLines := func(s string) string {
			var result strings.Builder
			for y, line := range strings.Split(s, "\n") {
				if _, text, ok := strings.Cut(line, "message "); ok {
					fmt.Fprintf(&result, "%d %s\n", y, text)
				}
			}
			return result.String()
		}
		if got := view(); messageLines(got) != messageLines(before) {
			p.Fatalf("prepend moved the reader\nwas %q\nnow %q", before, got)
		}
		for range 100 {
			var cmd tea.Cmd
			m, cmd = m.Update(wheel)
			if cmd != nil {
				p.Fatal("read beyond end of history")
			}
		}
		if !strings.Contains(view(), "message 00") {
			p.Fatal("oldest message unreachable")
		}
	})
}
