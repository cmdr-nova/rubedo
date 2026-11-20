package acp

import (
	"encoding/json"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

func requestID(value string) request {
	return request{ID: json.RawMessage(value)}
}

func kinds(effects []effect) []string {
	names := make([]string, 0, len(effects))
	for _, item := range effects {
		names = append(names, effectName(item))
	}
	return names
}

func effectName(item effect) string {
	switch item.(type) {
	case clearReconciliationEffect:
		return "clear"
	case admitEffect:
		return "admit"
	case submitEffect:
		return "submit"
	case compactEffect:
		return "compact"
	case respondEffect:
		return "respond"
	case finishEffect:
		return "finish"
	case cancelEffect:
		return "cancel"
	case diagnosticEffect:
		return "diagnostic"
	case fetchWindowEffect:
		return "window"
	case updateEffect:
		return "update"
	}
	return "unknown"
}

func response(effects []effect) (sdk.PromptResponse, bool) {
	for _, item := range effects {
		switch current := item.(type) {
		case respondEffect:
			result, ok := current.result.(sdk.PromptResponse)
			return result, ok
		case finishEffect:
			result, ok := current.result.(sdk.PromptResponse)
			return result, ok
		}
	}
	return sdk.PromptResponse{}, false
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
	if got := kinds(effects); len(got) != 2 || got[0] != "clear" || got[1] != "admit" {
		t.Fatalf("unexpected effects: %v", got)
	}
	if st.active != queued || st.queued != nil {
		t.Fatalf("queued prompt not admitted after turn: %+v", st)
	}
}

func TestCancelAnswersCompactWithoutWaitingForTheDaemon(t *testing.T) {
	var st sessionState
	effects, refusal := st.acceptCompact(requestID("2"))
	if refusal != nil || len(effects) != 1 || kinds(effects)[0] != "compact" {
		t.Fatalf("compact not accepted: %v %v", kinds(effects), refusal)
	}
	effects = st.cancel()
	result, ok := response(effects)
	if !ok || result.StopReason != sdk.StopReasonCancelled || st.active != nil {
		t.Fatalf("compact cancel did not clear the activity: %+v", st)
	}
}

// A session lost during a compaction answers the compaction with the
// failure. The compaction's own result, or a cancel, arriving before that
// answer is written must not answer the request again.
func TestALostCompactionIsAnsweredOnce(t *testing.T) {
	for _, late := range []string{"result", "cancel"} {
		var st sessionState
		effects, _ := st.acceptCompact(requestID("1"))
		compaction := effects[0].(compactEffect).activity
		answers := 0
		count := func(effects []effect) {
			for _, item := range effects {
				switch item.(type) {
				case respondEffect, finishEffect:
					answers++
				}
			}
		}
		count(st.markLost("observation_uncertain", "stream closed"))
		if late == "result" {
			count(st.completeCompact(compaction, daemon.CompactionResult{}, nil, "s", true))
		} else {
			count(st.cancel())
		}
		count(st.responseWritten(compaction))
		if answers != 1 || st.active != nil {
			t.Fatalf("%s after loss: %d answers, active %v", late, answers, st.active)
		}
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
	if got := kinds(effects); len(got) != 2 || got[1] != "admit" || st.active != queued {
		t.Fatalf("barrier did not release the queued prompt: %v", got)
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
	if got := kinds(effects); len(got) != 1 || got[0] != "admit" || st.active != queued || st.queued != nil {
		t.Fatalf("queued prompt was not admitted: %v", got)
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
		t.Fatalf("compact did not queue: %v %v", kinds(effects), refusal)
	}
	queued := st.queued
	effects = st.responseWritten(st.active)
	found := false
	for _, name := range kinds(effects) {
		if name == "compact" {
			found = true
		}
	}
	if !found || st.active != queued || st.queued != nil {
		t.Fatalf("queued compact did not start: %v", kinds(effects))
	}
}

func TestConfigChangeIsRefusedWhileTheSessionIsBusy(t *testing.T) {
	var st sessionState
	if refusal := st.configRefusal(); refusal != nil {
		t.Fatalf("an idle session refused a config change: %v", refusal)
	}
	st.beginConfig()
	if refusal := st.configRefusal(); refusal == nil {
		t.Fatal("a config change in flight accepted another")
	}
	st.endConfig(false)
	st.active = &activity{kind: promptActivity, request: requestID("1"), phase: activityRunning}
	st.turn = "turn"
	if refusal := st.configRefusal(); refusal == nil || refusal.Data["reason"] != "busy" {
		t.Fatalf("a running turn accepted a config change: %v", refusal)
	}
	st.endConfig(true)
	if st.observation != lost {
		t.Fatalf("a closed session kept observing: %v", st.observation)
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
