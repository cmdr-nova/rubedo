package acp

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

type activityKind uint8

const (
	promptActivity activityKind = iota
	compactActivity
	signInActivity
	signOutActivity
)

// isAccount reports whether the activity is a sign-in or a sign-out.
func (k activityKind) isAccount() bool {
	return k == signInActivity || k == signOutActivity
}

type activityPhase uint8

const (
	activityPending activityPhase = iota
	activityRunning
	activityFinishing
)

type activity struct {
	handle *daemon.OperationHandle
	// stop cancels a sign-in's or sign-out's requests.
	stop            context.CancelFunc
	key             string
	server          string
	original        []json.RawMessage
	retries         []json.RawMessage
	blocks          []json.RawMessage
	request         request
	kind            activityKind
	phase           activityPhase
	acknowledged    bool
	cancelRequested bool
	cancelSent      bool
}

func (a *activity) running() bool {
	return a.phase == activityRunning || a.phase == activityFinishing
}

type observation uint8

const (
	observing observation = iota
	preparing
	buffering
	disconnected
	lost
)

func promptEnded() sdk.PromptResponse { return sdk.PromptResponse{StopReason: sdk.StopReasonEndTurn} }

func promptCancelled() sdk.PromptResponse {
	return sdk.PromptResponse{StopReason: sdk.StopReasonCancelled}
}

type effect interface {
	apply(effectSession, effectOutput)
}

// effectSession performs activities against the attached session. The pure
// transitions produce effect values without depending on its implementation.
type effectSession interface {
	finishWithBarrier(finishEffect)
	announceAccepted(*activity)
	submit(*activity)
	admit(*activity)
	compact(*activity)
	startAccount(*activity)
	cancelInput(string, *activity)
	clearReconciliation()
	fetchContextWindow(int)
	update(any)
}

type effectOutput interface {
	respond(json.RawMessage, any, error)
	writeDiagnostic(string)
}

type respondEffect struct {
	result  any
	failure error
	request request
}

func (e respondEffect) apply(_ effectSession, out effectOutput) {
	out.respond(e.request.ID, e.result, e.failure)
}

type finishEffect struct {
	activity *activity
	result   any
	failure  error
	request  request
}

func (e finishEffect) apply(s effectSession, _ effectOutput) { s.finishWithBarrier(e) }

type acceptedEffect struct{ activity *activity }

func (e acceptedEffect) apply(s effectSession, _ effectOutput) { s.announceAccepted(e.activity) }

type submitEffect struct{ activity *activity }

func (e submitEffect) apply(s effectSession, _ effectOutput) { s.submit(e.activity) }

type admitEffect struct{ activity *activity }

func (e admitEffect) apply(s effectSession, _ effectOutput) { s.admit(e.activity) }

type compactEffect struct{ activity *activity }

func (e compactEffect) apply(s effectSession, _ effectOutput) { go s.compact(e.activity) }

type accountEffect struct{ activity *activity }

func (e accountEffect) apply(s effectSession, _ effectOutput) { s.startAccount(e.activity) }

type stopEffect struct{ activity *activity }

func (e stopEffect) apply(effectSession, effectOutput) { e.activity.stop() }

type cancelEffect struct {
	activity *activity
	id       string
}

func (e cancelEffect) apply(s effectSession, _ effectOutput) { s.cancelInput(e.id, e.activity) }

type diagnosticEffect struct{ message string }

func (e diagnosticEffect) apply(_ effectSession, out effectOutput) { out.writeDiagnostic(e.message) }

type clearReconciliationEffect struct{}

func (clearReconciliationEffect) apply(s effectSession, _ effectOutput) { s.clearReconciliation() }

type fetchWindowEffect struct{ generation int }

func (e fetchWindowEffect) apply(s effectSession, _ effectOutput) {
	go s.fetchContextWindow(e.generation)
}

type updateEffect struct{ update any }

func (e updateEffect) apply(s effectSession, _ effectOutput) { s.update(e.update) }

type sessionState struct {
	active      *activity
	queued      *activity
	failure     *rpcError
	turn        string
	inherited   []string
	observation observation
}

func (st *sessionState) promptRefusal() *rpcError {
	switch st.observation {
	case lost, disconnected:
		return uncertain(resumeForPrompt)
	case preparing, buffering:
		return refuseBusy("Session setup is in progress")
	case observing:
		return nil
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

func (st *sessionState) configRefusal() *rpcError {
	if st.observation == lost {
		return uncertain(resumeForConfig)
	}
	if st.observation != observing {
		return refuseBusy("Session setup is in progress")
	}
	if st.turnPending() {
		return refuseBusy("Wait for the current turn before changing its configuration")
	}
	return nil
}

func (st *sessionState) beginConfig() { st.observation = preparing }

func (st *sessionState) endConfig(closed bool) []effect {
	if closed {
		return st.markLost("Session closed while changing configuration")
	}
	if st.observation == preparing {
		st.observation = observing
	}
	return nil
}

func (st *sessionState) acceptPrompt(message request, blocks []json.RawMessage) ([]effect, *rpcError) {
	if refusal := st.promptRefusal(); refusal != nil {
		return nil, refusal
	}
	next := &activity{kind: promptActivity, request: message, blocks: blocks}
	if st.active != nil {
		if st.active.cancelRequested || st.active.phase == activityFinishing {
			return st.enqueue(next)
		}
		return nil, refuseBusy("A prompt is already active")
	}
	if st.blocked() {
		return st.enqueue(next)
	}
	st.active = next
	return []effect{admitEffect{activity: next}}, nil
}

func (st *sessionState) enqueue(next *activity) ([]effect, *rpcError) {
	if st.queued != nil {
		return nil, refuseBusy("An activity is already waiting")
	}
	st.queued = next
	return nil, nil
}

func startEffect(a *activity) effect {
	switch a.kind {
	case compactActivity:
		return compactEffect{activity: a}
	case signInActivity, signOutActivity:
		return accountEffect{activity: a}
	case promptActivity:
	}
	return admitEffect{activity: a}
}

func (st *sessionState) acceptCompact(message request) ([]effect, *rpcError) {
	return st.acceptLocal(&activity{kind: compactActivity, request: message})
}

// acceptAccount takes /mcp-sign-in or /mcp-sign-out (kind) for server, which
// waits for the running activity as /compact does.
func (st *sessionState) acceptAccount(message request, kind activityKind, server string) ([]effect, *rpcError) {
	return st.acceptLocal(&activity{kind: kind, request: message, server: server})
}

func (st *sessionState) acceptLocal(next *activity) ([]effect, *rpcError) {
	if refusal := st.promptRefusal(); refusal != nil {
		return nil, refusal
	}
	if st.active != nil || st.blocked() {
		return st.enqueue(next)
	}
	st.active = next
	return []effect{startEffect(next)}, nil
}

func (st *sessionState) submitted(a *activity, err error) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	if err != nil {
		if _, ambiguous := errors.AsType[*daemon.UncertainOutcomeError](err); ambiguous && a.running() {
			return nil
		}
		// A validation refusal proves the prompt never joined a turn.
		if api, definite := errors.AsType[*daemon.APIError](err); definite {
			switch api.Code {
			case "invalid_request", "image_invalid":
				return st.finish(a, "", daemonProblem(api))
			}
		}
		return st.markLost(err.Error())
	}
	return st.admitted(a)
}

func (st *sessionState) admitted(a *activity) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	var effects []effect
	if a.phase != activityRunning && a.original != nil {
		effects = append(effects, acceptedEffect{a})
	}
	a.phase = activityRunning
	if a.cancelRequested && !a.cancelSent {
		a.cancelSent = true
		return append(effects, cancelEffect{activity: a, id: a.handle.ID()})
	}
	return effects
}

func (st *sessionState) cancel() []effect {
	effects := []effect{}
	if st.queued != nil {
		effects = append(effects, respondEffect{request: st.queued.request, result: promptCancelled()})
		st.queued = nil
	}
	// A compaction already answered (the session was lost) waits only for
	// that answer's write.
	if st.active != nil && st.active.kind == compactActivity && st.active.phase != activityFinishing {
		effects = append(effects, respondEffect{request: st.active.request, result: promptCancelled()})
		st.active = nil
	}
	effects = append(effects, st.stopAccount()...)
	if st.active != nil {
		a := st.active
		a.cancelRequested = true
		if a.running() && a.phase != activityFinishing && !a.cancelSent && a.handle != nil {
			a.cancelSent = true
			effects = append(effects, cancelEffect{activity: a, id: a.handle.ID()})
		}
	}
	for _, id := range st.inherited {
		effects = append(effects, cancelEffect{id: id})
	}
	return effects
}

type cancellationResult string

const (
	cancelSettled            cancellationResult = "cancelled"
	cancelNotPending         cancellationResult = "not_pending"
	cancelInterruptRequested cancellationResult = "interrupt_requested"
	cancelSharedRunning      cancellationResult = "shared_running"
)

func (result cancellationResult) delivered(input protocol.Input) bool {
	switch result {
	case cancelSettled:
		return true
	case cancelNotPending:
		return input.Delivery != nil && cancellationResult(*input.Delivery) == cancelSettled
	case cancelInterruptRequested, cancelSharedRunning:
		return false
	}
	return false
}

func (st *sessionState) cancelled(id string, a *activity, err error, receipt protocol.InputCancellation) []effect {
	if a != nil && (st.active != a || a.phase == activityFinishing) {
		return nil
	}
	if err != nil {
		return st.markLost("Cancellation could not be reconciled")
	}
	result := cancellationResult(receipt.Result)
	switch {
	case result.delivered(receipt.Input):
		st.inherited = removeID(st.inherited, id)
		if a == nil {
			return st.admitQueued()
		}
		return st.finish(a, sdk.StopReasonCancelled, nil)
	case result == cancelNotPending, result == cancelInterruptRequested:
		return nil
	case result == cancelSharedRunning:
		return st.markLost("Daemon violated exclusive ACP input contract")
	default:
		return st.markLost("Unknown cancellation result")
	}
}

func (st *sessionState) finish(a *activity, reason sdk.StopReason, failure error) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	if a.cancelRequested && failure != nil {
		reason, failure = sdk.StopReasonCancelled, nil
	}
	a.phase = activityFinishing
	result := any(nil)
	if failure == nil {
		result = sdk.PromptResponse{StopReason: reason}
	}
	return []effect{finishEffect{activity: a, request: a.request, result: result, failure: failure}}
}

func (st *sessionState) responseWritten(a *activity) []effect {
	if st.active != a {
		return nil
	}
	st.active = nil
	st.turn = ""
	st.failure = nil
	return append([]effect{clearReconciliationEffect{}}, st.admitQueued()...)
}

func (st *sessionState) admitQueued() []effect {
	if st.active != nil || st.queued == nil || st.observation != observing || st.blocked() {
		return nil
	}
	next := st.queued
	st.queued = nil
	st.active = next
	return []effect{startEffect(next)}
}

func (st *sessionState) markLost(message string) []effect {
	st.observation = lost
	st.failure = problem(-32603, "observation_uncertain", message)
	effects := []effect{clearReconciliationEffect{}}
	if st.active == nil && st.queued == nil {
		effects = append(effects, diagnosticEffect{message: message})
	}
	if st.queued != nil {
		effects = append(effects, respondEffect{request: st.queued.request, failure: st.failure})
		st.queued = nil
	}
	if st.active != nil {
		effects = append(effects, st.stopAccount()...)
		effects = append(effects, st.finish(st.active, "", st.failure)...)
	}
	return effects
}

func (st *sessionState) turnMembership(turnID string, submissionIDs []string) []effect {
	if st.turn != "" && turnID != st.turn {
		return nil
	}
	owned := false
	if st.active != nil && st.active.handle != nil {
		owned = slices.Contains(submissionIDs, st.active.handle.ID())
	}
	if !owned {
		for _, id := range st.inherited {
			if slices.Contains(submissionIDs, id) {
				owned = true
				break
			}
		}
	}
	if !owned {
		return nil
	}
	st.turn = turnID
	if st.active == nil || st.active.handle == nil || !slices.Contains(submissionIDs, st.active.handle.ID()) {
		return nil
	}
	return st.admitted(st.active)
}

func (st *sessionState) turnCompleted(turnID string, submissionIDs []string, outcome daemon.TurnOutcome) []effect {
	if st.turn != turnID {
		return nil
	}
	st.inherited = removeAll(st.inherited, submissionIDs)
	if st.active == nil {
		st.turn = ""
		st.failure = nil
		return append([]effect{clearReconciliationEffect{}}, st.admitQueued()...)
	}
	switch outcome {
	case daemon.OutcomeInterrupted:
		return st.finish(st.active, sdk.StopReasonCancelled, nil)
	case daemon.OutcomeFailed:
		failure := st.failure
		if failure == nil {
			failure = internalError("The turn failed")
		}
		return st.finish(st.active, "", failure)
	case daemon.OutcomeCompleted:
		return st.finish(st.active, sdk.StopReasonEndTurn, nil)
	default:
		return st.finish(st.active, sdk.StopReasonEndTurn, nil)
	}
}

func (st *sessionState) completeCompact(a *activity, result daemon.CompactionResult, err error, sessionID string, compactionEnabled bool) []effect {
	if st.active != a || a.kind != compactActivity || a.phase == activityFinishing {
		return nil
	}
	st.active = nil
	effects := []effect{clearReconciliationEffect{}}
	if err != nil {
		effects = append(effects, respondEffect{request: a.request, failure: err})
		return append(effects, st.admitQueued()...)
	}
	if result.Failure != nil {
		id := compactionID(sessionID, a.request.ID)
		detail := boundedText(result.Failure.Detail, 4096)
		if compactionEnabled {
			effects = append(effects, updateEffect{update: sdk.SessionCompactionUpdate{SessionUpdate: string(updateCompaction), CompactionId: sdk.CompactionId(id), Status: sdk.CompactionStatusFailed, Error: sdk.PatchSet(detail)}})
		}
		effects = append(effects, updateEffect{update: chunkOf(updateAgentChunk, id, "Context compaction failed: "+detail)})
	}
	effects = append(effects, respondEffect{request: a.request, result: promptEnded()})
	return append(effects, st.admitQueued()...)
}

// stopAccount stops a running sign-in's or sign-out's requests, which then
// answers cancelled.
func (st *sessionState) stopAccount() []effect {
	a := st.active
	if a == nil || !a.kind.isAccount() || a.phase == activityFinishing || a.cancelSent {
		return nil
	}
	a.cancelSent = true
	return []effect{stopEffect{activity: a}}
}

// completeAccount answers sign-in or sign-out a with answer, or as cancelled
// with nothing else once the editor cancelled it.
func (st *sessionState) completeAccount(a *activity, answer contentChunk) []effect {
	if st.active != a || a.phase == activityFinishing {
		return nil
	}
	if a.cancelRequested {
		return st.finish(a, sdk.StopReasonCancelled, nil)
	}
	return append([]effect{updateEffect{update: answer}}, st.finish(a, sdk.StopReasonEndTurn, nil)...)
}

func compactionID(sessionID string, requestID json.RawMessage) string {
	return requestMessageID("acp-compaction-", sessionID, requestID)
}

// requestMessageID names the agent message a local command answers one
// request with.
func requestMessageID(prefix, sessionID string, requestID json.RawMessage) string {
	sum := sha256.Sum256([]byte(sessionID + "\x00" + string(requestID)))
	return prefix + hex.EncodeToString(sum[:12])
}

func removeAll(values, excluded []string) []string {
	kept := make([]string, 0, len(values))
	for _, value := range values {
		if !slices.Contains(excluded, value) {
			kept = append(kept, value)
		}
	}
	return kept
}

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

type usageState struct {
	pending []*daemon.Usage
	window  contextWindow
}

const maxPendingUsage = 16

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

func (u *usageState) invalidate() {
	u.window.generation++
	u.window.phase = windowUnknown
	u.window.tokens = 0
	u.pending = nil
}

func (u *usageState) take() []*daemon.Usage {
	pending := u.pending
	u.pending = nil
	return pending
}
