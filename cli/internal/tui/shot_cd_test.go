// The /cd question box and the moved session's banner and list row in every
// state a person sees, for the shot gallery.
package tui

import (
	"errors"
	"time"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

const cdShotTarget = "vassago:/home/ana/fleet"

func init() {
	bytes := int64(48_600_000)
	ready := daemon.TransferPreflight{Available: true, Host: "vassago", Home: "/home/ana/.albedo", Bytes: &bytes, Sessions: []string{"a", "b"}}
	refused := daemon.TransferPreflight{Reason: "vassago runs transfer protocol 1, this daemon 2; update albedo on vassago", Host: "vassago"}
	lacks := "core/sessions here lacks pending_switch_caller, pending_switch_provider, pending_switch_model"
	older := daemon.TransferPreflight{Reason: lacks, Code: daemon.TransferTargetOlder, Host: "vassago", Home: "/home/ana/.albedo", Sessions: []string{"a"}}
	pickOne := cdShotPicks(bytes, 1)
	pickTwo := cdShotPicks(bytes, 2)
	noProfile := daemon.TransferPreflight{
		Reason: "vassago has no claude profile: sign in there first", Host: "vassago", Sessions: []string{"a"},
		RunsThere: []daemon.RunsThere{{SessionID: "a", Name: "fleet rollout", Profile: "claude", Model: "claude-opus-5-5", Reason: "vassago has no claude profile: sign in there first"}},
	}
	tuishots.Register("cd",
		tuishots.State{Name: "checking", View: cdShot(func(q *cdQuestion) {})},
		tuishots.State{Name: "available", View: cdShot(func(q *cdQuestion) { q.checked(ready, nil) })},
		tuishots.State{Name: "available-no", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		})},
		tuishots.State{Name: "unavailable", View: cdShot(func(q *cdQuestion) { q.checked(refused, nil) })},
		tuishots.State{Name: "unavailable-older", View: cdShot(func(q *cdQuestion) { q.checked(older, nil) })},
		tuishots.State{Name: "unavailable-extension", View: cdShot(func(q *cdQuestion) {
			q.checked(daemon.TransferPreflight{Reason: "extension discord is built in here but failed to load, so it can't receive discord_bots", Code: daemon.TransferExtensionUnavailable, Host: "vassago", Sessions: []string{"a"}}, nil)
		})},
		tuishots.State{Name: "pick-one", View: cdShot(func(q *cdQuestion) { q.checked(pickOne, nil) })},
		tuishots.State{Name: "pick-one-second", View: cdShot(func(q *cdQuestion) {
			q.checked(pickOne, nil)
			q.key(keyDown)
			q.key(keyDown)
			q.key(keyEnter)
		})},
		tuishots.State{Name: "pick-two", View: cdShot(func(q *cdQuestion) {
			q.checked(pickTwo, nil)
			q.key(keyUp)
			q.key(keyUp)
		})},
		tuishots.State{Name: "pick-none-available", View: cdShot(func(q *cdQuestion) { q.checked(noProfile, nil) })},
		tuishots.State{Name: "unreachable", View: cdShot(func(q *cdQuestion) {
			q.checked(daemon.TransferPreflight{}, errors.New("could not check vassago: ssh: connect to host vassago port 22: Operation timed out"))
		})},
		tuishots.State{Name: "moving", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.move = cdMoving, daemon.Move{State: "copying", BytesDone: 20_100_000, BytesTotal: bytes}
		})},
		tuishots.State{Name: "attaching", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase = cdAttaching
		})},
		tuishots.State{Name: "failed", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.failure = cdFailed, "vassago refused the copy: 507 transfer_space, needs 1.1 GiB, has 400 MiB"
		})},
		tuishots.State{Name: "failed-older", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.failure = cdFailed, lacks
			q.move = daemon.Move{State: "failed", Target: cdShotTarget, ErrorCode: daemon.TransferTargetOlder, Error: lacks}
		})},
		tuishots.State{Name: "failed-unsupported", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			missing := "this daemon has no extension discord to receive discord_bots"
			q.phase, q.failure = cdFailed, missing
			q.move = daemon.Move{State: "failed", Target: cdShotTarget, ErrorCode: daemon.TransferUnsupported, Error: missing}
		})},
		tuishots.State{Name: "hidden-progress", View: cdShot(func(q *cdQuestion) {
			q.checked(ready, nil)
			q.phase, q.hidden, q.move = cdMoving, true, daemon.Move{State: "copying", BytesDone: 20_100_000, BytesTotal: bytes}
		})},
		tuishots.State{Name: "moved-banner", View: movedChatShot("", false)},
		tuishots.State{Name: "moved-attaching", View: movedChatShot("opening it on vassago…", false)},
		tuishots.State{Name: "moved-attach-failed", View: movedChatShot("could not open it on vassago (albedo home /home/ana/.albedo): the daemon on vassago did not answer: connection refused", true)},
		tuishots.State{Name: "moved-in-list", View: movedListShot},
		tuishots.State{Name: "checklist", View: cdShot(func(q *cdQuestion) { checklistShot(q, cdShotBindings()) })},
		tuishots.State{Name: "checklist-later", View: cdShot(func(q *cdQuestion) {
			checklistShot(q, cdShotBindings())
			q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		})},
		tuishots.State{Name: "checklist-empty", View: cdShot(func(q *cdQuestion) { checklistShot(q, nil) })},
		tuishots.State{Name: "checklist-notes", View: cdShot(func(q *cdQuestion) {
			checklistShot(q, cdShotBindings())
			q.move.Lost = cdShotNotes()
		})},
		tuishots.State{Name: "checklist-notes-only", View: cdShot(func(q *cdQuestion) {
			checklistShot(q, nil)
			q.move.Lost = cdShotNotes()
		})},
		tuishots.State{Name: "checklist-reading", View: cdShot(func(q *cdQuestion) {
			q.transferID, q.phase, q.listed = "t", cdMoving, true
		})},
		tuishots.State{Name: "finishing", View: cdShot(func(q *cdQuestion) {
			checklistShot(q, cdShotBindings())
			q.phase = cdFinishing
		})},
		tuishots.State{Name: "finish-partial", View: cdShot(func(q *cdQuestion) {
			bindings := cdShotBindings()
			for i, status := range []string{"disarmed", "disarmed", "failed", "pending"} {
				bindings[i].Status = status
			}
			bindings[2].Error = "the webhook could not be disabled: database is locked"
			checklistShot(q, bindings)
			q.move.Error = "1 of 4 could not be disarmed; the move waits in its checklist"
		})},
		tuishots.State{Name: "pending-banner", View: pendingChatShot},
		tuishots.State{Name: "pending-in-list", View: pendingListShot(1)},
		tuishots.State{Name: "pending-in-list-unselected", View: pendingListShot(0)},
	)
}

// cdShotPicks is an available move of n sessions, each of which vassago can
// run only on another profile than its own, beside one it runs as it is.
func cdShotPicks(bytes int64, n int) daemon.TransferPreflight {
	p := daemon.TransferPreflight{Available: true, Host: "vassago", Home: "/home/ana/.albedo", Bytes: &bytes, Sessions: []string{"a", "b", "c"}}
	p.RunsThere = []daemon.RunsThere{
		{SessionID: "a", Name: "fleet rollout", Profile: "claude", Model: "claude-opus-5-5", Reason: "vassago has no claude profile: sign in there first", Alternatives: []string{"bedrock", "vertex"}},
		{SessionID: "b", Name: "scout", Profile: "codex", Model: "gpt-5.6-luna", OK: true},
		{SessionID: "c", Name: "reviewer", Profile: "openrouter", Model: "kimi-k3", Reason: "vassago's openrouter profile does not list kimi-k3", Alternatives: []string{"opencode-zen"}},
	}
	if n == 1 {
		p.RunsThere = p.RunsThere[:2]
		p.Sessions = p.Sessions[:2]
	}
	return p
}

// cdShotBindings are one binding of every kind a checklist lists.
func cdShotBindings() []daemon.MoveBinding {
	return []daemon.MoveBinding{
		{Kind: "schedule", ID: "s1", Label: "morning fleet report", Detail: "every 24h · summarise last night's rollouts and post the failures", Status: "pending"},
		{Kind: "heartbeat", ID: "h1", Label: "deploy queue", Detail: "every 15m · check the deploy queue", Status: "pending"},
		{Kind: "webhook", ID: "w1", Label: "github pushes", Detail: "github pushes", OldURL: "https://valefar.tail0a1b.ts.net:8790/hooks/wh_3f9a2c", NewURL: "https://vassago.tail0a1b.ts.net:8790/hooks/wh_3f9a2c", Status: "pending"},
		{Kind: "discord", ID: "d1", Label: "albedo#4471", Detail: "#fleet, #deploys and DMs from ana", Status: "pending"},
	}
}

// cdShotNotes are what a target says when it goes live: two hooks of one
// name from a parent and its child, and a bot.
func cdShotNotes() []string {
	return []string{
		"webhook alerts (wh_3f9a2c): rotate its secret here; it refuses deliveries until then",
		"webhook alerts (wh_81d0e7): rotate its secret and turn it on here; it refuses deliveries until then",
		"Discord bot albedo#4471 (d_5c21): enter its token here to bring it online",
	}
}

func checklistShot(q *cdQuestion, bindings []daemon.MoveBinding) {
	q.transferID, q.phase, q.listed = "t", cdChecklist, true
	q.move = daemon.Move{State: "checklist", Target: cdShotTarget, Bindings: bindings}
}

func cdShotSession() daemon.Session {
	return daemon.Session{ID: "a", Title: "fleet rollout", Workspace: shotHere, Model: "claude-opus-5-5", Provider: "claude"}
}

// cdShot draws the chat with the question over it, set up by setup.
func cdShot(setup func(*cdQuestion)) func(width, height int) string {
	return func(width, height int) string {
		session := cdShotSession()
		app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
		defer app.Chat.Close()
		app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
		// A live chat has had its first status by the time anyone types /cd.
		app.Chat.Status.Idle = true
		app.cd = newCDQuestion(session.ID, cdShotTarget, nil)
		setup(app.cd)
		app.syncMoveStatus()
		return app.Client.View().Content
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
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{moved, other}}, nil, shotHere, false, nil)
	app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
	app.SessionPicker.Init()
	return app.Client.View().Content
}

func pendingChatShot(width, height int) string {
	session := cdShotSession()
	session.MovePending = &daemon.SessionMovePending{TransferID: "t", Host: "vassago"}
	m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
	defer m.Close()
	m.Status.Idle = true
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

// pendingListShot lists a session whose move waits in its checklist beside
// a moved one, so the two can be told apart, the highlight down rows from
// the first.
func pendingListShot(down int) func(width, height int) string {
	return func(width, height int) string {
		other := daemon.Session{ID: "b", Title: "nix shim carry fix", Workspace: shotHere, Model: "claude-opus-5-5"}
		pending := cdShotSession()
		pending.MovePending = &daemon.SessionMovePending{TransferID: "t", Host: "vassago"}
		moved := daemon.Session{ID: "c", Title: "bonsai cache tuning", Workspace: shotHere, Model: "claude-opus-5-5"}
		moved.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "u", At: time.Now()}
		app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{other, pending, moved}}, nil, shotHere, false, nil)
		app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
		app.SessionPicker.Init()
		for range down {
			app.Client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		}
		return app.Client.View().Content
	}
}
