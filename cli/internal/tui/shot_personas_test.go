package tui

import (
	"errors"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	tuishots.Register("personas",
		tuishots.State{Name: "persona-chat-name", View: func(width, height int) string {
			conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
			session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
			m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
			m.AgentName = "Clementine"
			m.Status.Idle = true
			m.SetSize(width, height)
			m.appendSettledEntry(HistoryEntry{Kind: EntryUser, Speaker: "You", Text: "Will you keep these instructions when we resume?", Timestamp: 8})
			m.appendSettledEntry(HistoryEntry{Kind: EntryAssistant, Speaker: m.AgentName, Text: "The persona stays pinned when this session resumes.", Timestamp: 9})
			m.refreshViewportContent()
			return m.View()
		}},
		tuishots.State{Name: "new-session-persona-loading", View: func(width, height int) string {
			m := newPersonaPickerShot(width, height)
			return m.Client.View().Content
		}},
		tuishots.State{Name: "session-persona-loading", View: func(width, height int) string {
			m := sessionPersonaPickerShot(width, height)
			defer m.Chat.Close()
			return m.Client.View().Content
		}},
		tuishots.State{Name: "session-persona-applying", View: func(width, height int) string {
			m := startPersonaSwitchShot(width, height)
			defer m.Chat.Close()
			return m.Client.View().Content
		}},
		tuishots.State{Name: "session-persona-error", View: func(width, height int) string {
			m := startPersonaSwitchShot(width, height)
			defer m.Chat.Close()
			m.Client.Dispatch(sessionPersonaUpdatedMsg{Gen: m.personaGen, SessionID: m.ActiveSession.ID, Err: errors.New("session configuration changed")})
			return m.Client.View().Content
		}},
		tuishots.State{Name: "session-persona-defaults", View: func(width, height int) string {
			m := sessionPersonaPickerShot(width, height)
			defer m.Chat.Close()
			loadPersonaPickerShot(m)
			m.Client.Dispatch(tea.KeyPressMsg{Code: 'o', Mod: tea.ModCtrl})
			return m.Client.View().Content
		}},
		tuishots.State{Name: "new-session-persona-error", View: func(width, height int) string {
			m := newPersonaPickerShot(width, height)
			m.Client.Dispatch(personasLoadedMsg{Gen: m.SessionGen, Err: errors.New("catalog unavailable")})
			return m.Client.View().Content
		}},
		tuishots.State{Name: "new-session-persona-list", View: func(width, height int) string {
			return readyPersonaPickerShot(width, height).Client.View().Content
		}},
		tuishots.State{Name: "new-session-persona-filter", View: func(width, height int) string {
			m := readyPersonaPickerShot(width, height)
			for _, msg := range typedKeys("review") {
				m.Client.Dispatch(msg)
			}
			return m.Client.View().Content
		}},
	)
}

func newPersonaPickerShot(width, height int) *Workspace {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	m := NewWorkspace(conn, Bootstrap{}, nil, "/work/project", false, nil)
	m.Client.Dispatch(tea.WindowSizeMsg{Width: width, Height: height})
	m.Client.Dispatch(PickerSelectMsg{ID: "new"})
	return m
}

func readyPersonaPickerShot(width, height int) *Workspace {
	m := newPersonaPickerShot(width, height)
	loadPersonaPickerShot(m)
	return m
}

func loadPersonaPickerShot(m *Workspace) {
	m.Client.Dispatch(personasLoadedMsg{Gen: m.personaPickerGen(), ForSession: m.personaForSession, Personas: []daemon.Persona{
		{ID: "reviewer", Name: "Code reviewer", Description: "Find risks and edge cases", Model: new("openai/gpt-6")},
		{ID: "scribe", Name: "Release scribe", Description: "Concise release notes"},
	}})
}

func sessionPersonaPickerShot(width, height int) *Workspace {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work/project"}
	session.Status.Idle = true
	m := NewWorkspace(conn, Bootstrap{}, session, session.Workspace, false, nil)
	m.Client.Dispatch(tea.WindowSizeMsg{Width: width, Height: height})
	m.Client.Dispatch(ChatExecuteCommandMsg{Name: "/persona"})
	return m
}

func startPersonaSwitchShot(width, height int) *Workspace {
	m := sessionPersonaPickerShot(width, height)
	loadPersonaPickerShot(m)
	m.Client.Dispatch(tea.KeyPressMsg{Code: tea.KeyDown})
	if cmd := m.Client.Dispatch(tea.KeyPressMsg{Code: tea.KeyEnter}); cmd != nil {
		m.Client.Dispatch(cmd())
	}
	return m
}
