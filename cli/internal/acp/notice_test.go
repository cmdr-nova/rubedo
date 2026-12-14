package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
)

// A live daemon note, such as the warning that an editor's MCP server did
// not start, reaches the editor: as a notice when the editor presents them,
// else as agent text, which ACP's Notice allows ("Otherwise, Agents may use
// an agent message when the information should still be surfaced to the
// user"). A note the session replays, or one from another origin, does not.
func TestADaemonNoteReachesTheEditor(t *testing.T) {
	warning := "Warning: MCP server 'gone' is unavailable (it exited); its tools join the session once it connects"
	live := daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: warning, Sequence: 4}

	s, backend := testSession(t)
	s.notices = true
	s.observe(live)
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	if update["sessionUpdate"] != "notice" || update["severity"] != "info" || update["title"] != warning {
		t.Fatalf("notice: %v", update)
	}

	s, backend = testSession(t)
	s.observe(live)
	update = updateOf(t, writtenUpdates(t, s, backend)[0])
	content, _ := update["content"].(map[string]any)
	if update["sessionUpdate"] != "agent_message_chunk" || update["messageId"] != "acp-notice-4" || content["text"] != warning {
		t.Fatalf("agent text: %v", update)
	}

	s, backend = testSession(t)
	s.notices = true
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: warning, Sequence: 5, Replayed: true})
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "agent", Text: "progress", Sequence: 6})
	<-s.adapter.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("forwarded %d notes that are not live daemon notes", len(backend.written))
	}
}

// An attach that replaced the editor's MCP servers answers what preparing the
// session warned about, which comes before the stream it starts; the editor
// hears each warning once it has the session.
func TestAnAttachsWarningsReachTheEditor(t *testing.T) {
	d := newFakeDaemon(t)
	warning := "MCP server 'broken' is unavailable (it exited); its tools join the session once it connects"
	d.warnings = []any{warning}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	e.waitUntil("the warning", func() bool {
		return e.chunks(session, "agent_message_chunk") == "Warning: "+warning
	})
}

// An editor that presents notices hears an attach's warnings as notices on
// every attach the adapter makes: session/new, session/load, and the
// reattach after an idle session lost its stream, which keeps presenting
// later daemon notes as notices.
func TestANoticeEditorHearsWarningsOnEveryAttach(t *testing.T) {
	d := newFakeDaemon(t)
	warning := "MCP server 'broken' is unavailable (it exited); its tools join the session once it connects"
	d.warnings = []any{warning}
	e := startEditor(t, d.start())
	e.result(e.request("initialize", map[string]any{"protocolVersion": 1, "clientCapabilities": map[string]any{"session": map[string]any{"notices": map[string]any{}}}}))
	session := e.newSession()
	e.waitUntil("the session/new warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 1 })
	e.result(e.request("session/load", attachParams(session)))
	e.waitUntil("the session/load warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 2 })

	e.waitUntil("the session stream", func() bool { return d.subscribed(session) })
	d.crash()
	e.noted("while idle; the next prompt reattaches")
	if reason := e.stopReason(e.response(e.prompt(session, "after the restart"))); reason != "end_turn" {
		t.Fatalf("prompt after the restart answered %q", reason)
	}
	e.waitUntil("the reattach's warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 3 })
	note := "MCP server 'broken' connected"
	d.publish(d.session(session), map[string]any{"type": "note", "data": map[string]any{"origin": "daemon", "text": note}})
	e.waitUntil("the later note as a notice", func() bool { return e.noticeCount(session, note) == 1 })
	if text := e.chunks(session, "agent_message_chunk"); strings.Contains(text, "Warning") || strings.Contains(text, note) {
		t.Fatalf("a notice went out as agent text: %q", text)
	}
}

// noticeCount counts the notice updates for session titled title.
func (e *fakeEditor) noticeCount(session, title string) int {
	count := 0
	for _, update := range e.updates(session) {
		if update["sessionUpdate"] == "notice" && update["title"] == title {
			count++
		}
	}
	return count
}

// An attach's warnings reach the editor before any live update, here a note
// the stream carried while session/load replayed history.
func TestAttachWarningsComeBeforeLiveUpdates(t *testing.T) {
	a, backend := testAdapter(t)
	a.capabilities.notices = true
	backend.warnings = []string{"broken"}
	a.watch = func(ctx context.Context, consume func(daemon.StreamEvent) error, subscribed func()) error {
		if err := consume(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "live", Sequence: 1}); err != nil {
			return err
		}
		subscribed()
		<-ctx.Done()
		return ctx.Err()
	}
	a.handle(request{ID: json.RawMessage(`1`), Method: methodLoad, Params: lifecycleParams()}, "test")
	var titles []string
	deadline := time.After(30 * time.Second)
	for len(titles) < 2 {
		select {
		case data := <-backend.written:
			var message struct {
				Params struct {
					Update map[string]any `json:"update"`
				} `json:"params"`
			}
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			if message.Params.Update["sessionUpdate"] == "notice" {
				titles = append(titles, message.Params.Update["title"].(string))
			}
		case <-deadline:
			t.Fatalf("notices %q", titles)
		}
	}
	if titles[0] != "Warning: broken" || titles[1] != "live" {
		t.Fatalf("notices in order %q", titles)
	}
}

// A warning or daemon note that is empty or only whitespace tells the editor
// nothing, as a notice or as agent text.
func TestABlankWarningSendsNothing(t *testing.T) {
	for _, notices := range []bool{true, false} {
		s, backend := testSession(t)
		s.notices = notices
		s.warnings = []string{"", " \n\t"}
		s.announceWarnings()
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "\n ", Sequence: 2})
		<-s.adapter.writer.flush()
		if len(backend.written) != 0 {
			t.Fatalf("notices=%v: sent %s for blank text", notices, <-backend.written)
		}
	}
}

// For a v2 editor without notices, each daemon note is agent text under its
// own message id; idle notes, however many, never fill the identities a turn
// reconciles and so never lose the session.
func TestIdleNotesNeverFillReconciliation(t *testing.T) {
	s, backend := testSession(t)
	s.v2 = true
	go func() {
		for {
			select {
			case <-backend.written:
			case <-t.Context().Done():
				return
			}
		}
	}()
	s.mu.Lock()
	defer s.mu.Unlock()
	for sequence := range int64(maxReconciliationEntries + 1) {
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "probe failed", Sequence: sequence + 1})
	}
	if s.observation != observing {
		t.Fatalf("idle notes lost the session: %v", s.failure)
	}
}

// For an editor without notices, a daemon note that arrives while a prompt
// runs waits until that prompt is answered, so it never joins the streamed
// reply.
func TestANoteDuringATurnWaitsForItsAnswer(t *testing.T) {
	s, backend := testSession(t)
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	receive(t, backend.submitted)
	close(backend.ack)
	s.mu.Lock()
	id := s.active.handle.ID()
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnMembership, TurnID: "turn", SubmissionIDs: []string{id}})
	s.observe(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "reply", Text: "Hel"})
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "server came back", Sequence: 5})
	s.observe(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "reply", Text: "lo"})
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnCompleted, TurnID: "turn", Outcome: daemon.OutcomeCompleted, SubmissionIDs: []string{id}})
	s.mu.Unlock()
	var order []string
	deadline := time.After(30 * time.Second)
	for !slices.Contains(order, "server came back") {
		select {
		case data := <-backend.written:
			var message struct {
				Params struct {
					Update struct {
						Content struct {
							Text string `json:"text"`
						} `json:"content"`
					} `json:"update"`
				} `json:"params"`
				ID json.RawMessage `json:"id"`
			}
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			if message.ID != nil {
				order = append(order, "answer")
			} else {
				order = append(order, message.Params.Update.Content.Text)
			}
		case <-deadline:
			t.Fatalf("written %q", order)
		}
	}
	if answer := slices.Index(order, "answer"); answer < 0 || answer > slices.Index(order, "server came back") {
		t.Fatalf("the note joined the turn: %q", order)
	}
}

// Notes held during a turn keep one copy of each text and at most
// maxHeldNotes, the newest, and say how many older ones were dropped.
func TestHeldNotesAreBounded(t *testing.T) {
	s, backend := testSession(t)
	s.mu.Lock()
	s.turn = "turn"
	for i := range maxHeldNotes + 3 {
		s.notice(fmt.Sprintf("note %d", i), fmt.Sprintf("acp-notice-%d", i))
		s.notice(fmt.Sprintf("note %d", i), fmt.Sprintf("acp-notice-again-%d", i))
	}
	s.turn = ""
	s.runEffects(nil)
	s.mu.Unlock()
	var texts []string
	for _, message := range writtenUpdates(t, s, backend) {
		content, _ := updateOf(t, message)["content"].(map[string]any)
		texts = append(texts, content["text"].(string))
	}
	want := []string{"albedo dropped 3 earlier notes it held during the turn."}
	for i := 3; i < maxHeldNotes+3; i++ {
		want = append(want, fmt.Sprintf("note %d", i))
	}
	if !slices.Equal(texts, want) {
		t.Fatalf("released %q", texts)
	}
}

// An editor that stops reading loses the oldest notices, not its adapter:
// notes alone never fill the stdout queue, and once the editor reads again
// it hears the newest and how many were dropped.
func TestAStalledEditorDropsNoticesNotTheAdapter(t *testing.T) {
	s, backend := testSession(t)
	s.notices = true
	padding := strings.Repeat("n", 1024)
	count := int64(2 * maxUnsent / len(padding))
	s.mu.Lock()
	for sequence := range count {
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: fmt.Sprintf("%d %s", sequence, padding), Sequence: sequence + 1})
	}
	s.mu.Unlock()
	if s.adapter.ctx.Err() != nil || s.adapter.writer.failure() != nil {
		t.Fatalf("notes ended the adapter: %v", s.adapter.writer.failure())
	}
	last := fmt.Sprintf("%d %s", count-1, padding)
	dropped := false
	for title := ""; title != last; {
		var data []byte
		select {
		case data = <-backend.written:
		case <-time.After(30 * time.Second):
			t.Fatal("the newest note never arrived")
		}
		for line := range bytes.Lines(data) {
			var message struct {
				Params struct {
					Update struct {
						Title string `json:"title"`
					} `json:"update"`
				} `json:"params"`
			}
			if err := json.Unmarshal(line, &message); err != nil {
				t.Fatal(err)
			}
			title = message.Params.Update.Title
			dropped = dropped || strings.HasPrefix(title, "albedo dropped ")
		}
	}
	if !dropped {
		t.Fatal("nothing said that notices were dropped")
	}
}
