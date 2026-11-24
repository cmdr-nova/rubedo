package tui

import (
	"fmt"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/property"
	"pgregory.net/rapid"
)

// A turn can straddle any number of HTTP history pages. Its footer must
// agree with the recorded input and outcome after those pages are joined.
func TestReplySignoffsSurviveHistoryPagination(t *testing.T) {
	property.Check(t, func(p *rapid.T) {
		var events []daemon.StreamEvent
		var replies []string
		var durations []int64
		var moods []mood
		stamp := int64(1000)
		add := func(kind daemon.EventType, text, origin string) {
			stamp += rapid.Int64Range(1, 8000).Draw(p, "interval")
			events = append(events, daemon.StreamEvent{Type: kind, Text: text, Origin: origin, Timestamp: new(stamp), EntryID: fmt.Sprint(len(events) + 1), Replayed: true})
		}
		for i := range 3 {
			add(daemon.EventUser, "prompt", "")
			start := stamp
			stopped := rapid.Bool().Draw(p, "interrupted")
			pieces := 1
			if stopped {
				pieces = rapid.IntRange(0, 2).Draw(p, "partial replies")
			}
			var text []string
			for j := range pieces {
				s := fmt.Sprintf("**reply %d.%d**", i, j)
				text = append(text, s)
				add(daemon.EventMessage, s, "")
			}
			if stopped {
				add(daemon.EventNote, "The user stopped this response here.", "note")
			}
			replies = append(replies, strings.Join(text, "\n\n"))
			durations = append(durations, stamp-start)
			moods = append(moods, outcome(false, stopped, stamp-start))
		}
		m := newTestChatModel(t, &daemon.Session{ID: "s"})
		m.SetSize(80, 24)
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset, Snapshot: &daemon.Session{Status: daemon.AgentStatus{Idle: true}}})
		first := rapid.IntRange(0, len(events)-1).Draw(p, "snapshot start")
		for _, event := range events[first:] {
			m.handleStreamEvent(event)
		}
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventUsage, Replayed: true, EndsIdleHistory: true})
		for first > 0 {
			start := rapid.IntRange(0, first-1).Draw(p, "page start")
			m.loadingOlder = true
			m = m.showOlder(ChatOlderLoadedMsg{SessionID: m.SessionID, Generation: m.Generation, Page: &daemon.HistoryPage{Events: events[start:first]}})
			first = start
		}
		seen := 0
		for _, e := range m.History.Entries() {
			if e.Kind != EntryTurnEnd {
				continue
			}
			if seen >= len(replies) {
				p.Fatal("duplicate signoff")
			}
			text, ok := m.replyMarkdown(entryKey(e))
			if e.ElapsedMs != durations[seen] || e.Mood != moods[seen] || text != replies[seen] || ok != (text != "") {
				p.Fatalf("turn %d: duration %d/%d, mood %s/%s, copy %q/%q", seen, e.ElapsedMs, durations[seen], e.Mood, moods[seen], text, replies[seen])
			}
			seen++
		}
		if seen != len(replies) {
			p.Fatalf("got %d footers for %d turns", seen, len(replies))
		}
	})
}
