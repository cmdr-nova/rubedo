// The session list in every state a person sees, for the shot gallery. A
// plain test run draws each state and writes nothing.
package tui

import (
	"errors"
	"fmt"
	"time"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	ctrl := func(r rune) tea.Msg { return tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl} }
	registerShots("sessions",
		shotState{"list", sessionsShot(nil)},
		shotState{"filtering", sessionsShot(nil, typedKeys("warm")...)},
		shotState{"unicode-filtering", sessionsShot(func(m *SessionViewer) {
			m.SetSessions([]daemon.Session{{ID: "unicode", Title: "日本語 café c++", Workspace: "/tmp/𐐀-search"}}, nil)
		}, typedKeys("café")...)},
		shotState{"no-match", sessionsShot(nil, typedKeys("zzz")...)},
		shotState{"action-row", sessionsShot(func(m *SessionViewer) { m.focus("new") })},
		shotState{"preview-loading", sessionsShot(func(m *SessionViewer) { m.focus("week") })},
		shotState{"renaming", sessionsShot(nil, ctrl('r'))},
		shotState{"archive", sessionsShot(func(m *SessionViewer) { m.OpenArchive() })},
		shotState{"archive-confirm", sessionsShot(func(m *SessionViewer) { m.OpenArchive() }, ctrl('d'))},
		shotState{"archive-empty", sessionsShot(func(m *SessionViewer) {
			m.SetSessions([]daemon.Session{{ID: "pin", Title: "Only live session"}}, nil)
			m.OpenArchive()
		})},
		shotState{"notice", sessionsShot(func(m *SessionViewer) {
			m.notice = "could not rename: the daemon refused the name"
		})},
		shotState{"loading", func(width, height int) string {
			m := NewSessionViewer("/Users/dawn/proj/albedo")
			m.SetSize(width, height)
			return m.View()
		}},
		shotState{"empty", func(width, height int) string {
			m := sessionsModel(width, height, nil)
			m.SetSessions(nil, nil)
			return m.View()
		}},
		shotState{"confirm-enter", sessionsShot(func(m *SessionViewer) { m.OpenArchive() }, ctrl('d'), enter)},
		shotState{"long-scrolled", sessionsShot(func(m *SessionViewer) {
			m.SetSessions(manySessions(m.clock(), 30, false), nil)
			m.focus(fmt.Sprintf("s%02d", 29))
		})},
		shotState{"archive-several", sessionsShot(func(m *SessionViewer) {
			m.SetSessions(append(manySessions(m.clock(), 2, false), manySessions(m.clock(), 5, true)...), nil)
			m.OpenArchive()
		})},
		// The root model owns the I/O; these are what it leaves after a refusal.
		shotState{"rename-failed", sessionsRefused(func(m *SessionViewer) {
			m.notice = operationError(errors.New("the session changed since the list loaded"), "Could not rename the session: ", "")
		}, append([]tea.Msg{ctrl('r')}, append(typedKeys(" again"), enter)...)...)},
		shotState{"archive-failed", sessionsRefused(func(m *SessionViewer) {
			m.Saving, m.notice = false, "Could not archive the session: daemon connection unavailable"
		}, ctrl('a'))},
	)
}

// sessionsRefused presses keys, then applies what the root model does when
// the daemon refuses what they asked for.
func sessionsRefused(refused func(*SessionViewer), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := sessionsModel(width, height, nil)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		refused(&m)
		return m.View()
	}
}

// manySessions is count sessions an hour apart, live or archived.
func manySessions(now time.Time, count int, archived bool) []daemon.Session {
	titles := []string{"Fix flaky warm test", "Read the folder picker spec", "Trim the quota footer", "Port the tree picker", "Bisect the ssh master drop"}
	prefix := "s"
	if archived {
		prefix = "a"
	}
	sessions := make([]daemon.Session, count)
	for i := range sessions {
		at := now.Add(-time.Duration(i+1) * time.Hour).Unix()
		sessions[i] = daemon.Session{ID: fmt.Sprintf("%s%02d", prefix, i), Title: titles[i%len(titles)], Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &at, Archived: archived, TranscriptCount: 4 + i}
	}
	return sessions
}

// typedKeys is the keystrokes that type text into a picker.
func typedKeys(text string) []tea.Msg {
	var keys []tea.Msg
	for _, r := range text {
		keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	return keys
}

// sessionsModel is the list at a terminal size, with the fixtures every
// state shares, and setup applied before any keys.
func sessionsModel(width, height int, setup func(*SessionViewer)) SessionViewer {
	now := time.Date(2026, 9, 23, 12, 0, 0, 0, time.Local)
	recent, older := now.Add(-5*time.Minute).Unix(), now.Add(-3*24*time.Hour).Unix()
	m := viewerAt(now)
	m.SetSize(width, height)
	m.Fetch = func(string) tea.Cmd { return nil }
	m.SetSessions([]daemon.Session{
		{ID: "pin", Title: "Refactor the session viewer", Model: "claude-sonnet-4", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &recent, Pinned: true, Cursor: &daemon.Cursor{}, TranscriptCount: 42},
		{ID: "live", Title: "Fix flaky warm test", Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &recent, Cursor: &daemon.Cursor{}, TranscriptCount: 9},
		{ID: "week", Title: "Read the folder picker spec", Model: "claude-opus-4", Workspace: "/Users/dawn/proj/other", LastAssistantAt: &older, TranscriptCount: 3},
		{ID: "old", Title: "Design notes for the archive", Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", Archived: true},
	}, nil)
	// The screen is open before anything acts on it: it has built its rows.
	m.Init()
	m.focus("live")
	m.previews["live"] = &cachedPreview{stamp: recent, SessionPreview: daemon.SessionPreview{Items: []daemon.PreviewItem{
		{Type: "user", Preview: "why does the warm test flake under load"},
		{Type: "tool", Preview: "read"}, {Type: "tool", Preview: "read"}, {Type: "tool", Preview: "bash"},
		{Type: "assistant", Preview: "the cache ttl was racing the stamp"},
	}}}
	if setup != nil {
		setup(&m)
	}
	return m
}

// sessionsShot draws the list after setup and keys.
func sessionsShot(setup func(*SessionViewer), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := sessionsModel(width, height, setup)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}
