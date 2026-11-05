// The /cd question box and the moved session's banner and list row in every
// state a person sees, for the shot gallery.
package tui

import (
	"errors"
	"time"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
)

const cdShotTarget = "vassago:/home/ana/fleet"

func init() {
	bytes := int64(48_600_000)
	ready := daemon.TransferPreflight{Available: true, Host: "vassago", Home: "/home/ana/.albedo", Bytes: &bytes, Sessions: []string{"a", "b"}}
	refused := daemon.TransferPreflight{Reason: "vassago runs transfer protocol 1, this daemon 2; update albedo on vassago", Host: "vassago"}
	registerShots("cd",
		shotState{"checking", cdShot(func(q *cdQuestion) {})},
		shotState{"available", cdShot(func(q *cdQuestion) { q.checked(ready, nil) })},
		shotState{"available-no", cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		})},
		shotState{"unavailable", cdShot(func(q *cdQuestion) { q.checked(refused, nil) })},
		shotState{"unreachable", cdShot(func(q *cdQuestion) {
			q.checked(daemon.TransferPreflight{}, errors.New("could not check vassago: ssh: connect to host vassago port 22: Operation timed out"))
		})},
		shotState{"moving", cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.move = cdMoving, daemon.Move{State: "copying", BytesDone: 20_100_000, BytesTotal: bytes}
		})},
		shotState{"attaching", cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase = cdAttaching
		})},
		shotState{"failed", cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.failure = cdFailed, "vassago refused the copy: 507 transfer_space, needs 1.1 GiB, has 400 MiB"
		})},
		shotState{"hidden-progress", cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.hidden, q.move = cdMoving, true, daemon.Move{State: "copying", BytesDone: 20_100_000, BytesTotal: bytes}
		})},
		shotState{"moved-banner", movedChatShot("", false)},
		shotState{"moved-attaching", movedChatShot("opening it on vassago…", false)},
		shotState{"moved-attach-failed", movedChatShot("could not open it on vassago (albedo home /home/ana/.albedo): the daemon on vassago did not answer: connection refused", true)},
		shotState{"moved-in-list", movedListShot},
	)
}

func cdShotSession() daemon.Session {
	return daemon.Session{ID: "a", Title: "fleet rollout", Workspace: shotHere, Model: "claude-opus-5-5", Provider: "claude"}
}

// cdShot draws the chat with the question over it, set up by setup.
func cdShot(setup func(*cdQuestion)) func(width, height int) string {
	return func(width, height int) string {
		session := cdShotSession()
		app := NewAppModel(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
		defer app.Chat.Close()
		app.Update(tea.WindowSizeMsg{Width: width, Height: height})
		// A live chat has had its first status by the time anyone types /cd.
		app.Chat.Status.Idle = true
		app.cd = newCDQuestion(session.ID, cdShotTarget, nil)
		setup(app.cd)
		app.syncMoveStatus()
		return app.View().Content
	}
}

func movedChatShot(note string, failed bool) func(width, height int) string {
	return func(width, height int) string {
		session := cdShotSession()
		session.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "t", At: time.Now()}
		m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
		defer m.Close()
		m.Status.Idle = true
		m.SetSize(width, height)
		if note != "" {
			m.attaching(note, failed)
		}
		m.refreshViewportContent()
		return m.View()
	}
}

func movedListShot(width, height int) string {
	moved := cdShotSession()
	moved.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "t", At: time.Now()}
	other := daemon.Session{ID: "b", Title: "nix shim carry fix", Workspace: shotHere, Model: "claude-opus-5-5"}
	app := NewAppModel(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{moved, other}}, nil, shotHere, false, nil)
	app.Update(tea.WindowSizeMsg{Width: width, Height: height})
	app.SessionPicker.Init()
	return app.View().Content
}
