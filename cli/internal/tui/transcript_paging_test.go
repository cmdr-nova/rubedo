package tui

import (
	"fmt"
	"strconv"
	"strings"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"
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
			events = append(events, daemon.StreamEvent{Type: kind, Text: text, Origin: origin, Timestamp: new(stamp), EntryID: strconv.Itoa(len(events) + 1), Replayed: true})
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

// A salvaged stop note closes the reply at the note's durable position. Keep
// that boundary when the reply is restored from the reset or an older page.
func TestReplayStampsSalvagedSignoff(t *testing.T) {
	property.Check(t, func(p *rapid.T) {
		first := rapid.Int64Range(1, 100_000).Draw(p, "first position")
		stamp := int64(1000)
		events := []daemon.StreamEvent{
			{Type: daemon.EventUser, Replayed: true, EntryID: "input", Position: first, Timestamp: &stamp, Text: "prompt"},
			{Type: daemon.EventMessage, Replayed: true, EntryID: "answer", Position: first + 1, Timestamp: &stamp, Text: "reply"},
			{Type: daemon.EventNote, Replayed: true, EntryID: "stop", Position: first + 2, Timestamp: &stamp, Origin: "note", Text: "The user stopped this response here."},
			{Type: daemon.EventMessage, Replayed: true, EntryID: "empty", Position: first + 3, Timestamp: &stamp},
		}
		m := newTestChatModel(t, &daemon.Session{ID: "s"})
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventReset})
		for _, event := range events {
			m.handleStreamEvent(event)
		}
		paged, _ := replayTranscript(events, m.AgentName)
		for _, entries := range [][]HistoryEntry{m.History.Entries(), paged} {
			if len(entries) != 4 || entries[3].Kind != EntryTurnEnd || entries[3].Seq != first+2 {
				p.Fatalf("restore lost the signoff position: %+v", entries)
			}
		}
		// A wire commit still stamps a live signoff.
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventUser, Text: "another prompt"})
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventMessage, Text: "another reply"})
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventTurnCompleted})
		m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventCommitted, Seq: first + 4})
		last := m.History.Entries()[m.History.Len()-1]
		if last.Kind != EntryTurnEnd || last.Seq != first+4 {
			p.Fatalf("live commit lost the signoff position: %+v", last)
		}
	})
}
