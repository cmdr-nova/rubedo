package acp

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

// activityKind says which daemon operation an ACP prompt started.
type activityKind uint8

const (
	promptActivity activityKind = iota
	compactActivity
)

// activityPhase is the point an activity reached in its response lifecycle.
// A finishing activity has queued its response; the editor may already have
// read it before the writer barrier clears the activity.
type activityPhase uint8

const (
	activityPending activityPhase = iota
	activityRunning
	activityFinishing
)

type activity struct {
	kind            activityKind
	handle          *daemon.OperationHandle
	request         request
	blocks          []json.RawMessage
	phase           activityPhase
	cancelRequested bool
	cancelSent      bool
}

func (a *activity) running() bool {
	return a.phase == activityRunning || a.phase == activityFinishing
}

// observation is the trust state of the daemon event stream for one session.
type observation uint8

const (
	observing observation = iota
	preparing
	buffering
	uncertain
)

type effectKind uint8

const (
	respondEffect effectKind = iota
	finishEffect
	submitEffect
	admitEffect
	compactEffect
	cancelEffect
	diagnosticEffect
	clearReconciliationEffect
	fetchWindowEffect
	emitUpdateEffect
)

// effect is one IO action a pure transition asks the adapter to perform.
type effect struct {
	kind       effectKind
	activity   *activity
	id         string
	request    request
	result     any
	failure    error
	message    string
	generation int
}

// sessionState is the whole mutable lifecycle of one ACP session. Only the
// transition methods below mutate it; the adapter executes the effects.
type sessionState struct {
	observation observation
	active      *activity
	queued      *activity
	turn        string
	inherited   []string
	failure     *rpcError
}

func (st *sessionState) busy() *rpcError {
	switch st.observation {
	case uncertain:
		return problem(-32603, "observation_uncertain", "Resume the session before sending another prompt")
	case preparing, buffering:
		return problem(-32602, "busy", "Session setup is in progress")
	}
	return nil
}

func (st *sessionState) blocked() bool {
	return st.turn != "" || len(st.inherited) > 0
}

func (st *sessionState) turnPending() bool {
	if st.observation != observing || st.queued != nil {
		return true
	}
	if st.active != nil {
		return st.active.phase != activityFinishing
	}
	return st.blocked()
}

// acceptPrompt either starts a prompt, queues it behind the current work, or
// refuses it. It never creates two foreground activities.
func (st *sessionState) acceptPrompt(message request, blocks []json.RawMessage) ([]effect, *rpcError) {
	if refusal := st.busy(); refusal != nil {
		return nil, refusal
	}
	next := &activity{kind: promptActivity, request: message, blocks: blocks}
	if st.active != nil {
		if st.active.cancelRequested || st.active.phase == activityFinishing {
			if st.queued != nil {
				return nil, problem(-32602, "busy", "A prompt is already waiting")
			}
			st.queued = next
			return nil, nil
		}
		return nil, problem(-32602, "busy", "A prompt is already active")
	}
	if st.blocked() {
		if st.queued != nil {
			return nil, problem(-32602, "busy", "A prompt is already waiting")
		}
		st.queued = next
		return nil, nil
	}
	st.active = next
	return []effect{{kind: admitEffect, activity: next}}, nil
}

// startEffect begins the right kind of queued activity.
func startEffect(a *activity) effect {
	if a.kind == compactActivity {
		return effect{kind: compactEffect, activity: a}
	}
	return effect{kind: admitEffect, activity: a}
}

// acceptCompact uses the same activity slot as a prompt. A command sent during
// a turn waits for it instead of failing the editor's prompt.
func (st *sessionState) acceptCompact(message request) ([]effect, *rpcError) {
	if refusal := st.busy(); refusal != nil {
		return nil, refusal
	}
	next := &activity{kind: compactActivity, request: message}
	if st.active != nil || st.blocked() {
		if st.queued != nil {
			return nil, problem(-32602, "busy", "An activity is already waiting")
		}
		st.queued = next
		return nil, nil
	}
	st.active = next
	return []effect{startEffect(next)}, nil
}

// submitted acknowledges an admission result from Prepare and Submit.
func (st *sessionState) submitted(a *activity, err error) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	if err != nil {
		if _, uncertain := err.(*daemon.UncertainOutcomeError); uncertain && a.running() {
			return nil
		}
		return st.markLost("observation_uncertain", err.Error())
	}
	a.phase = activityRunning
	if a.cancelRequested && !a.cancelSent {
		a.cancelSent = true
		return []effect{{kind: cancelEffect, activity: a, id: a.handle.ID()}}
	}
	return nil
}

// admitted records that the daemon accepted the activity's input.
func (st *sessionState) admitted(a *activity) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	a.phase = activityRunning
	if a.cancelRequested && !a.cancelSent {
		a.cancelSent = true
		return []effect{{kind: cancelEffect, activity: a, id: a.handle.ID()}}
	}
	return nil
}

// cancel answers work that has not reached the daemon and marks running work.
func (st *sessionState) cancel() []effect {
	var effects []effect
	if st.queued != nil {
		effects = append(effects, effect{kind: respondEffect, request: st.queued.request, result: stopReason("cancelled")})
		st.queued = nil
	}
	if st.active != nil && st.active.kind == compactActivity {
		effects = append(effects, effect{kind: respondEffect, request: st.active.request, result: stopReason("cancelled")})
		st.active = nil
	}
	if st.active != nil {
		a := st.active
		a.cancelRequested = true
		if a.running() && a.phase != activityFinishing && !a.cancelSent && a.handle != nil {
			a.cancelSent = true
			effects = append(effects, effect{kind: cancelEffect, activity: a, id: a.handle.ID()})
		}
	}
	for _, id := range st.inherited {
		effects = append(effects, effect{kind: cancelEffect, id: id})
	}
	return effects
}

// cancelled applies the daemon's cancellation receipt. The stream, not the
// receipt, settles a turn that was already finished when cancellation raced it.
func (st *sessionState) cancelled(id string, a *activity, err error, receipt protocol.InputCancellation) []effect {
	if a != nil && (st.active != a || a.phase == activityFinishing) {
		return nil
	}
	if err != nil {
		return st.markLost("observation_uncertain", "Cancellation could not be reconciled")
	}
	switch receipt.Result {
	case "cancelled":
		st.inherited = removeID(st.inherited, id)
		if a != nil {
			return st.finish(a, "cancelled", nil)
		}
		return st.admitQueued()
	case "not_pending":
		if receipt.Input.Delivery == nil || *receipt.Input.Delivery != "cancelled" {
			return nil
		}
		st.inherited = removeID(st.inherited, id)
		if a != nil {
			return st.finish(a, "cancelled", nil)
		}
		return st.admitQueued()
	case "interrupt_requested":
		return nil
	case "shared_running":
		return st.markLost("observation_uncertain", "Daemon violated exclusive ACP input contract")
	default:
		return st.markLost("observation_uncertain", "Unknown cancellation result")
	}
	return nil
}

func stopReason(value string) map[string]any {
	return map[string]any{"stopReason": value}
}

// finish queues exactly one response for the matching activity.
func (st *sessionState) finish(a *activity, reason string, failure error) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	if a.cancelRequested && failure != nil {
		reason, failure = "cancelled", nil
	}
	a.phase = activityFinishing
	result := any(nil)
	if failure == nil {
		result = stopReason(reason)
	}
	return []effect{{kind: finishEffect, activity: a, request: a.request, result: result, failure: failure}}
}

// responseWritten clears a finished activity and admits the queued prompt.
func (st *sessionState) responseWritten(a *activity) []effect {
	if st.active != a {
		return nil
	}
	st.active = nil
	st.turn = ""
	st.failure = nil
	effects := []effect{{kind: clearReconciliationEffect}}
	return append(effects, st.admitQueued()...)
}

// admitQueued starts the next prompt once no turn or activity owns the session.
func (st *sessionState) admitQueued() []effect {
	if st.active != nil || st.queued == nil || st.observation != observing || st.blocked() {
		return nil
	}
	next := st.queued
	st.queued = nil
	st.active = next
	return []effect{startEffect(next)}
}

// lose is terminal until the editor reattaches.
func (st *sessionState) markLost(reason, message string) []effect {
	st.observation = uncertain
	st.failure = problem(-32603, reason, message)
	var effects []effect
	effects = append(effects, effect{kind: clearReconciliationEffect})
	if st.active == nil && st.queued == nil {
		effects = append(effects, effect{kind: diagnosticEffect, message: message})
	}
	if st.queued != nil {
		effects = append(effects, effect{kind: respondEffect, request: st.queued.request, failure: st.failure})
		st.queued = nil
	}
	if st.active != nil {
		effects = append(effects, st.finish(st.active, "", st.failure)...)
	}
	return effects
}

// turnMembership binds the daemon's turn to the matching activity. A turn
// carrying only another input's identity must not become this session's turn:
// every later output event would then be filtered against the wrong turn.
func (st *sessionState) turnMembership(turnID string, submissionIDs []string) []effect {
	if st.turn != "" && turnID != st.turn {
		return nil
	}
	owned := false
	if st.active != nil && st.active.handle != nil {
		owned = contains(submissionIDs, st.active.handle.ID())
	}
	if !owned {
		for _, id := range st.inherited {
			if contains(submissionIDs, id) {
				owned = true
				break
			}
		}
	}
	if !owned {
		return nil
	}
	st.turn = turnID
	if st.active == nil || st.active.handle == nil || !contains(submissionIDs, st.active.handle.ID()) {
		return nil
	}
	return st.admitted(st.active)
}

// turnCompleted settles the turn and either finishes the activity or clears it.
func (st *sessionState) turnCompleted(turnID string, submissionIDs []string, outcome daemon.TurnOutcome) []effect {
	if st.turn != turnID {
		return nil
	}
	st.inherited = removeAll(st.inherited, submissionIDs)
	if st.active == nil {
		st.turn = ""
		st.failure = nil
		effects := []effect{{kind: clearReconciliationEffect}}
		return append(effects, st.admitQueued()...)
	}
	switch outcome {
	case daemon.OutcomeInterrupted:
		return st.finish(st.active, "cancelled", nil)
	case daemon.OutcomeFailed:
		failure := st.failure
		if failure == nil {
			failure = problem(-32603, "failed", "The turn failed")
		}
		return st.finish(st.active, "", failure)
	default:
		return st.finish(st.active, "end_turn", nil)
	}
}

// completeCompact settles a /compact activity with the daemon's verdict.
func (st *sessionState) completeCompact(a *activity, result daemon.CompactionResult, err error, sessionID string, compactionEnabled bool) []effect {
	if st.active != a || a.kind != compactActivity {
		return nil
	}
	st.active = nil
	effects := []effect{{kind: clearReconciliationEffect}}
	if err != nil {
		effects = append(effects, effect{kind: respondEffect, request: a.request, failure: err})
		return append(effects, st.admitQueued()...)
	}
	if result.Failure != nil {
		id := compactionID(sessionID, a.request.ID)
		detail := boundedText(result.Failure.Detail, 4096)
		if compactionEnabled {
			effects = append(effects, effect{kind: emitUpdateEffect, result: map[string]any{
				"sessionUpdate": "compaction_update", "compactionId": id,
				"status": "failed", "error": detail,
			}})
		}
		effects = append(effects, effect{kind: emitUpdateEffect, result: map[string]any{
			"sessionUpdate": "agent_message_chunk", "messageId": id,
			"content": map[string]string{"type": "text", "text": "Context compaction failed: " + detail},
		}})
	}
	effects = append(effects, effect{kind: respondEffect, request: a.request, result: stopReason("end_turn")})
	return append(effects, st.admitQueued()...)
}

// compactionID is stable for one session and never reuses a raw JSON-RPC id.
func compactionID(sessionID string, requestID json.RawMessage) string {
	sum := sha256.Sum256([]byte(sessionID + "\x00" + string(requestID)))
	return "acp-compaction-" + hex.EncodeToString(sum[:12])
}

func contains(values []string, want string) bool {
	for _, value := range values {
		if value == want {
			return true
		}
	}
	return false
}

func removeAll(values, excluded []string) []string {
	kept := make([]string, 0, len(values))
	for _, value := range values {
		if !contains(excluded, value) {
			kept = append(kept, value)
		}
	}
	return kept
}

// windowPhase is how much the adapter knows about the session context window.
type windowPhase uint8

const (
	windowUnknown windowPhase = iota
	windowFetching
	windowKnown
	windowUnavailable
)

type contextWindow struct {
	phase      windowPhase
	tokens     int
	generation int
}

// usageState owns the window lookup and the bounded usage queue. ACP requires
// both token counts on a usage_update, so nothing is emitted before a window is
// known.
type usageState struct {
	window  contextWindow
	pending []*daemon.Usage
}

const maxPendingUsage = 16

// add queues one usage event and asks for a window lookup when none is in
// flight or already tried for this generation.
func (u *usageState) add(info *daemon.Usage) (int, bool) {
	if info == nil {
		return 0, false
	}
	if len(u.pending) == maxPendingUsage {
		u.pending = u.pending[1:]
	}
	u.pending = append(u.pending, info)
	if u.window.phase == windowUnavailable {
		u.window.generation++
		u.window.phase = windowUnknown
	}
	if u.window.phase != windowUnknown {
		return 0, false
	}
	u.window.phase = windowFetching
	return u.window.generation, true
}

// resolve records a window read. It returns the queued usage only when the
// generation still matches and a real window was found.
func (u *usageState) resolve(tokens *int, generation int) []*daemon.Usage {
	if u.window.generation != generation {
		return nil
	}
	if tokens == nil || *tokens < 0 {
		u.window.phase = windowUnavailable
		u.pending = nil
		return nil
	}
	u.window.phase = windowKnown
	u.window.tokens = *tokens
	pending := u.pending
	u.pending = nil
	return pending
}

// invalidate forgets the window and any usage that depended on it.
func (u *usageState) invalidate() {
	u.window.generation++
	u.window.phase = windowUnknown
	u.window.tokens = 0
	u.pending = nil
}

// take returns all queued usage events, leaving the queue empty.
func (u *usageState) take() []*daemon.Usage {
	pending := u.pending
	u.pending = nil
	return pending
}
