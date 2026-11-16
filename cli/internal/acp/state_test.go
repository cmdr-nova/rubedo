// Package acp state tests cover the pure lifecycle transitions. A real daemon
// cannot force the interleavings (write barrier, inherited turn, window retry)
// that these values decide, so E2E would reach them only flakily.
package acp

import (
	"encoding/json"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

func requestID(value string) request {
	return request{ID: json.RawMessage(value)}
}

func TestAcceptPromptQueuesBehindAnInheritedTurn(t *testing.T) {
	var st sessionState
	st.inherited = []string{"old"}
	st.turn = "old"
	effects, refusal := st.acceptPrompt(requestID("1"), nil)
	if refusal != nil {
		t.Fatalf("prompt refused: %v", refusal)
	}
	if len(effects) != 0 || st.queued == nil || st.active != nil {
		t.Fatalf("prompt should be queued: %+v", st)
	}
	queued := st.queued
	effects = st.turnCompleted("old", []string{"old"}, daemon.OutcomeCompleted)
	if len(effects) != 2 || st.active != queued || st.queued != nil {
		t.Fatalf("queued prompt not admitted after turn: %+v", st)
	}
	if effects[0].kind != clearReconciliationEffect || effects[1].kind != admitEffect {
		t.Fatalf("unexpected effects: %+v", effects)
	}
}

func TestCancelAnswersCompactWithoutWaitingForTheDaemon(t *testing.T) {
	var st sessionState
	effects, refusal := st.acceptCompact(requestID("2"))
	if refusal != nil || len(effects) != 1 || effects[0].kind != compactEffect {
		t.Fatalf("compact not accepted: %+v %v", effects, refusal)
	}
	effects = st.cancel()
	if len(effects) != 1 || effects[0].kind != respondEffect || st.active != nil {
		t.Fatalf("compact cancel did not clear the activity: %+v", st)
	}
}

func TestFinishingActivityDefersTheNextPrompt(t *testing.T) {
	var st sessionState
	st.active = &activity{request: requestID("1"), phase: activityFinishing}
	effects, refusal := st.acceptPrompt(requestID("2"), nil)
	if refusal != nil || len(effects) != 0 || st.queued == nil {
		t.Fatalf("prompt should wait for the write barrier: %+v %v", st, refusal)
	}
	queued := st.queued
	effects = st.responseWritten(st.active)
	if len(effects) != 2 || effects[1].kind != admitEffect || st.active != queued {
		t.Fatalf("barrier did not release the queued prompt: %+v", effects)
	}
}

func TestInheritedCancellationAdmitsQueuedPrompt(t *testing.T) {
	var st sessionState
	st.inherited = []string{"old"}
	if _, refusal := st.acceptPrompt(requestID("2"), nil); refusal != nil || st.queued == nil {
		t.Fatalf("prompt should wait for the inherited turn: %+v %v", st, refusal)
	}
	queued := st.queued
	effects := st.cancelled("old", nil, nil, protocol.InputCancellation{Result: "cancelled"})
	if len(effects) != 1 || effects[0].kind != admitEffect || st.active != queued || st.queued != nil {
		t.Fatalf("queued prompt was not admitted: %+v", effects)
	}
}

func TestStrayTurnMembershipDoesNotBindTheSession(t *testing.T) {
	var st sessionState
	st.turn = "owned"
	st.inherited = []string{"owned-input"}
	st.turnMembership("other", []string{"stray-input"})
	if st.turn != "owned" {
		t.Fatalf("stray turn stole the session: %q", st.turn)
	}
	st.turnMembership("owned", []string{"owned-input"})
	if st.turn != "owned" {
		t.Fatalf("owned turn was lost: %q", st.turn)
	}
}

func TestCompactQueuesBehindAnActivePrompt(t *testing.T) {
	var st sessionState
	st.active = &activity{kind: promptActivity, request: requestID("1"), phase: activityRunning}
	effects, refusal := st.acceptCompact(requestID("2"))
	if refusal != nil || len(effects) != 0 || st.queued == nil || st.queued.kind != compactActivity {
		t.Fatalf("compact did not queue: %+v %v", st, refusal)
	}
	queued := st.queued
	effects = st.responseWritten(st.active)
	found := false
	for _, effect := range effects {
		if effect.kind == compactEffect {
			found = true
		}
	}
	if !found || st.active != queued || st.queued != nil {
		t.Fatalf("queued compact did not start: %+v", effects)
	}
}

func TestUsageWindowTransitions(t *testing.T) {
	var usage usageState
	info := &daemon.Usage{}
	generation, fetch := usage.add(info)
	if !fetch || generation != 0 {
		t.Fatalf("first usage should fetch the window: %d %v", generation, fetch)
	}
	usage.add(info)
	if _, fetch = usage.add(info); fetch {
		t.Fatal("second usage started another window lookup")
	}
	if usage.resolve(nil, generation) != nil || usage.window.phase != windowUnavailable {
		t.Fatalf("absent window should not release usage: %+v", usage)
	}
	if _, fetch = usage.add(info); !fetch {
		t.Fatal("usage after an unavailable window should retry")
	}
	window := 200000
	pending := usage.resolve(&window, 1)
	if len(pending) != 1 || usage.window.phase != windowKnown {
		t.Fatalf("window did not release queued usage: %+v", usage)
	}
}
