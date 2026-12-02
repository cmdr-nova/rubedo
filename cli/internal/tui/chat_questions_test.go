package tui

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/property"
	"albedo/cli/internal/testutil/tuishots"
	"errors"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

func sampleQuestionSet(blocking bool) daemon.QuestionSet {
	return daemon.QuestionSet{
		ID:       "q_01",
		Title:    "CLI auth design",
		Blocking: blocking,
		Status:   "open",
		Revision: 1,
		Questions: []daemon.QuestionItem{
			{
				ID:          "auth",
				Label:       "Auth",
				Question:    "Which auth flow should we use for the CLI?",
				Recommended: []int{0},
				Options: []daemon.QuestionOption{
					{Label: "Device code", Description: "Works headless over SSH; polls token endpoint"},
					{Label: "Local callback", Description: "One-click browser redirect on localhost"},
					{Label: "Manual paste", Description: "Zero local HTTP server"},
				},
			},
			{
				ID:          "scopes",
				Label:       "Scopes",
				Question:    "Which optional capabilities should this grant include?",
				Multi:       true,
				Recommended: []int{0, 1},
				Options: []daemon.QuestionOption{
					{Label: "Read sessions", Description: "List and attach to existing sessions"},
					{Label: "Manage webhooks", Description: "Create and rotate session webhooks"},
				},
			},
			{
				ID:          "notes",
				Label:       "Notes",
				Question:    "Any constraints to keep in mind?",
				Placeholder: "optional notes…",
			},
		},
	}
}

func TestQuestionDockSingleMultiCustomAndBlank(t *testing.T) {
	var dock questionDock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	if !dock.focused() {
		t.Fatal("blocking question set should focus immediately")
	}

	// Pick option 1 via digit key, then enter to advance to question 2.
	dock.handleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	if act := dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != questionNone {
		t.Fatalf("expected advance on multi-question set, got %v", act)
	}
	if dock.qIdx != 1 {
		t.Fatalf("expected qIdx 1, got %d", dock.qIdx)
	}

	// Multi-select: toggle 1 and 2, then add custom text on row 3.
	dock.handleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	dock.handleKey(tea.KeyPressMsg{Code: '2', Text: "2"})
	dock.handleKey(tea.KeyPressMsg{Code: '3', Text: "3"})
	for _, r := range "extra" {
		dock.handleKey(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	if act := dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != questionNone {
		t.Fatalf("expected advance to question 3, got %v", act)
	}
	if dock.qIdx != 2 {
		t.Fatalf("expected qIdx 2, got %d", dock.qIdx)
	}

	// Leave question 3 blank and press enter -> review tab, then enter -> submit.
	if act := dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != questionNone || !dock.review {
		t.Fatalf("expected review tab, got act=%v review=%v", act, dock.review)
	}
	if act := dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != questionSubmit {
		t.Fatalf("expected submit from review tab, got %v", act)
	}

	payload := dock.buildPayload(set)
	authMap, ok := payload["auth"].(map[string]any)
	if !ok || len(authMap["selected"].([]string)) != 1 || authMap["selected"].([]string)[0] != "Device code" {
		t.Fatalf("unexpected auth payload: %#v", payload["auth"])
	}
	scopesMap, ok := payload["scopes"].(map[string]any)
	if !ok || len(scopesMap["selected"].([]string)) != 2 || scopesMap["custom"].(string) != "extra" {
		t.Fatalf("unexpected scopes payload: %#v", payload["scopes"])
	}
	if payload["notes"] != nil {
		t.Fatalf("expected nil for blank notes question, got %#v", payload["notes"])
	}
}

func TestQuestionDockAsyncDoesNotStealFocusWhileTyping(t *testing.T) {
	var dock questionDock
	dock.applySets([]daemon.QuestionSet{sampleQuestionSet(false)}, true, false)

	if dock.focused() || !dock.stowed {
		t.Fatal("async question arriving while typing in composer must stow cleanly")
	}
	rows := dock.stowedRows(90)
	if len(rows) != 1 || !strings.Contains(rows[0], "CLI auth design") || !strings.Contains(rows[0], "0/3") {
		t.Fatalf("unexpected stowed row: %q", rows)
	}
}

// TestQuestionDockTypedTextIsNeverACommand types runs of letters and
// punctuation at every question of generated sets. A character must never
// answer or dismiss the set, whichever row the cursor is on, and must land in
// that question's own answer.
func TestQuestionDockTypedTextIsNeverACommand(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		set := daemon.QuestionSet{ID: "q", Blocking: true, Status: "open", Revision: 1}
		for i := range rapid.IntRange(1, 4).Draw(t, "questions") {
			item := daemon.QuestionItem{ID: string(rune('a' + i)), Label: "L", Question: "?"}
			for range rapid.IntRange(0, 6).Draw(t, "options") {
				item.Options = append(item.Options, daemon.QuestionOption{Label: "opt"})
			}
			item.Multi = rapid.Bool().Draw(t, "multi")
			set.Questions = append(set.Questions, item)
		}
		var dock questionDock
		dock.applySets([]daemon.QuestionSet{set}, false, false)
		for at := range set.Questions {
			dock.qIdx, dock.typing, dock.review = at, false, false
			dock.cursor = rapid.IntRange(0, len(set.Questions[at].Options)).Draw(t, "cursor")
			typed := rapid.StringOfN(rapid.RuneFrom([]rune("sdeqxyn[]?!-é界")), 1, 12, -1).Draw(t, "typed")
			for _, r := range typed {
				if act := dock.handleKey(tea.KeyPressMsg{Code: r, Text: string(r)}); act != questionNone {
					t.Fatalf("typing %q at question %d gave action %v", typed, at, act)
				}
			}
			if dock.qIdx != at || dock.review {
				t.Fatalf("typing %q moved off question %d", typed, at)
			}
			if got := dock.draftFor(set.ID, set.Questions[at].ID).custom; got != typed {
				t.Fatalf("typed %q, draft holds %q", typed, got)
			}
		}
	})
}

func TestQuestionDockDismissPasteAndRefusal(t *testing.T) {
	var dock questionDock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	// A paste becomes one line in the own-answer row, replacing the pick.
	dock.handleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	dock.paste("device code\nover ssh")
	if got := dock.formatAnswer(set.ID, set.Questions[0]); got != "device code over ssh" || !dock.typing {
		t.Fatalf("paste gave %q, typing=%v", got, dock.typing)
	}
	// A long own answer wraps instead of running off the row.
	dock.paste(strings.Repeat("word ", 30))
	for _, row := range dock.dockRows(40, 40) {
		if strings.Contains(row, "…") && strings.Contains(row, "word") {
			t.Fatalf("own answer was cut: %q", row)
		}
	}
	if act := dock.handleKey(tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}); act != questionDismiss {
		t.Fatalf("ctrl+d should dismiss while typing, got %v", act)
	}

	// A refused answer keeps its error through the reload that follows it.
	m := shotQuestionModel(set, false, false, false, false)
	m, _ = m.update(ChatQuestionsSettledMsg{Err: errors.New("inbox is full"), SessionID: m.SessionID, Generation: m.Generation})
	m, _ = m.update(ChatQuestionsLoadedMsg{Sets: []daemon.QuestionSet{set}, SessionID: m.SessionID, Generation: m.Generation, RequestGen: m.questions.reqGen})
	if m.questions.errMsg != "inbox is full" {
		t.Fatalf("error lost on reload: %q", m.questions.errMsg)
	}
	// The person's message from another client re-reads the open sets: a set
	// answered on a Discord card sends this client no notice of its own.
	before := m.questions.reqGen
	m, _ = m.update(ChatStreamEventMsg{SessionID: m.SessionID, Generation: m.Generation, Event: daemon.StreamEvent{Type: daemon.EventUser, Text: "answered CLI auth design in Discord"}})
	if m.questions.reqGen != before+1 {
		t.Fatalf("a user message with a set open asked for %d reads", m.questions.reqGen-before)
	}
	// An older read must not replace a newer one.
	m, _ = m.update(ChatQuestionsLoadedMsg{SessionID: m.SessionID, Generation: m.Generation, RequestGen: m.questions.reqGen - 1})
	if !m.questions.hasOpen() {
		t.Fatal("a superseded read cleared the open sets")
	}
}

func TestQuestionDockStowPreservesDraftsAndEscExitsTyping(t *testing.T) {
	var dock questionDock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	// Enter custom typing on option row 4.
	dock.handleKey(tea.KeyPressMsg{Code: '4', Text: "4"})
	if !dock.typing {
		t.Fatal("expected typing mode on custom row")
	}
	for _, r := range "pkce" {
		dock.handleKey(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	// First Esc leaves typing mode without stowing.
	dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEscape})
	if dock.typing || dock.stowed {
		t.Fatalf("first esc should exit typing only: typing=%v stowed=%v", dock.typing, dock.stowed)
	}
	// Second Esc stows dock while keeping draft.
	dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEscape})
	if !dock.stowed {
		t.Fatal("second esc should stow dock")
	}
	if got := dock.formatAnswer(set.ID, set.Questions[0]); got != "pkce" {
		t.Fatalf("draft lost on stow: got %q", got)
	}
}

func TestQuestionDockSingleQuestionSubmitsDirectly(t *testing.T) {
	var dock questionDock
	single := daemon.QuestionSet{
		ID:       "q_single",
		Title:    "Migration",
		Blocking: true,
		Status:   "open",
		Revision: 1,
		Questions: []daemon.QuestionItem{
			{
				ID:       "m",
				Label:    "Mode",
				Question: "Backfill or lazy?",
				Options: []daemon.QuestionOption{
					{Label: "Backfill"},
					{Label: "Lazy"},
				},
			},
		},
	}
	dock.applySets([]daemon.QuestionSet{single}, false, false)
	dock.handleKey(tea.KeyPressMsg{Code: '2', Text: "2"})
	if act := dock.handleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != questionSubmit {
		t.Fatalf("single question enter should submit directly, got %v", act)
	}
}

func shotQuestionModel(set daemon.QuestionSet, running, stowed, review bool, pickFirst bool) ChatModel {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/ana/proj/albedo", Model: "claude-opus-4-6", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Running = running
	m.Status.Idle = !running
	m.appendSettledEntry(HistoryEntry{Kind: EntryUser, Speaker: "you", Text: "let's design the new CLI login flow", Timestamp: 1})
	m.appendSettledEntry(HistoryEntry{Kind: EntryAssistant, Speaker: "albedo", Text: "i mapped out the OAuth grant routes and token store. weigh in on a few choices below.", Timestamp: 2})
	m.questions.applySets([]daemon.QuestionSet{set}, stowed, false)
	if pickFirst {
		m.questions.toggleOption(set.ID, set.Questions[0], 0)
		m.questions.toggleOption(set.ID, set.Questions[1], 0)
		m.questions.toggleOption(set.ID, set.Questions[1], 1)
	}
	m.questions.review = review
	return m
}

func shot(set daemon.QuestionSet, running, stowed, review, pickFirst bool, prepare func(*ChatModel)) func(w, h int) string {
	return func(w, h int) string {
		m := shotQuestionModel(set, running, stowed, review, pickFirst)
		if prepare != nil {
			prepare(&m)
		}
		m.SetSize(w, h)
		return m.View()
	}
}

func init() {
	single := daemon.QuestionSet{
		ID: "q_02", Blocking: true, Status: "open", Revision: 1,
		Questions: []daemon.QuestionItem{{
			ID: "m", Label: "Mode", Question: "Backfill the column now, or fill it lazily on read?",
			Options: []daemon.QuestionOption{{Label: "Backfill"}, {Label: "Lazy"}},
		}},
	}
	tuishots.Register("questions",
		tuishots.State{Name: "questions-blocking", View: shot(sampleQuestionSet(true), false, false, false, false, nil)},
		tuishots.State{Name: "questions-multi", View: shot(sampleQuestionSet(false), true, false, false, true, func(m *ChatModel) {
			m.questions.qIdx = 1
		})},
		tuishots.State{Name: "questions-own-answer", View: shot(sampleQuestionSet(true), false, false, false, false, func(m *ChatModel) {
			m.questions.paste("device code, but fall back to a pasted token when the poll times out behind a proxy")
		})},
		tuishots.State{Name: "questions-free-text", View: shot(sampleQuestionSet(true), false, false, false, true, func(m *ChatModel) {
			m.questions.qIdx = 2
		})},
		tuishots.State{Name: "questions-review", View: shot(sampleQuestionSet(true), false, false, true, true, nil)},
		tuishots.State{Name: "questions-refused", View: shot(single, false, false, false, false, func(m *ChatModel) {
			m.questions.errMsg = "question set was already updated"
		})},
		tuishots.State{Name: "questions-sending", View: shot(single, false, false, false, false, func(m *ChatModel) {
			m.questions.submitting = true
		})},
		tuishots.State{Name: "questions-stowed", View: shot(sampleQuestionSet(true), false, true, false, false, func(m *ChatModel) {
			m.questions.stowed = true
		})},
		tuishots.State{Name: "questions-async-stowed", View: shot(sampleQuestionSet(false), true, true, false, false, nil)},
	)
}
