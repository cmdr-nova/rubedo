package acp

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	sdk "github.com/coder/acp-go-sdk"
	"pgregory.net/rapid"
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
	case accountEffect:
		return "account"
	case stopEffect:
		return "stop"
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
		count(st.markLost("stream closed"))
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

// A session lost while a sign-in or sign-out runs stops its request, as a
// cancel does, besides answering it with the failure, so no sign-in starts
// on the daemon for a session the editor was told is lost.
func TestALostSessionStopsItsAccountRequest(t *testing.T) {
	for _, kind := range []activityKind{signInActivity, signOutActivity} {
		var st sessionState
		if _, refusal := st.acceptAccount(requestID("1"), kind, "docs"); refusal != nil {
			t.Fatal(refusal)
		}
		if lost := kinds(st.markLost("stream closed")); !slices.Contains(lost, "stop") {
			t.Fatalf("activity %v after loss: %v", kind, lost)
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

// stateRun replays generated histories against sessionState and checks the
// rules of robot-docs/acp.md "Session lifecycle" after every step: each prompt
// or compaction request is answered once (a refusal is its answer), one
// activity runs at a time and none starts while the session is lost or being
// reconfigured, a cancel answers what waits with cancelled, and a session with
// work in flight refuses a configuration change, and a cancel answers a
// waiting request and a running compaction with cancelled at once. A second
// prompt while one runs is refused as busy; a successor to a cancelled prompt
// waits in the one queued slot. A sign-in or sign-out is an activity as a
// compaction is, but a cancel answers it only once its requests stop. The harness plays the session
// runtime and the daemon around the reducer: it gives admitted prompts their
// handles and reports submissions, turn membership, turn ends, cancellation
// receipts, compaction results, and response writes, in any order the
// generator picks, including stale and stray ones.
type stateRun struct {
	t         *rapid.T
	requests  map[string]*modelRequest
	written   map[*activity]bool
	submitted map[*activity]bool
	turns     map[*activity]string
	// activities the editor cancelled while they ran
	cancelled map[*activity]bool
	// inherited inputs from an earlier attachment still unsettled, each
	// joined to its own turn (named by the input) or still waiting
	inherited map[string]bool
	// started in order; the harness drives only the newest
	started []*activity
	cancels []cancelEffect
	log     []string
	st      sessionState
	next    int
	lost    bool
	config  bool
}

type modelRequest struct {
	result   *sdk.PromptResponse
	finished *activity // answered by a finish whose write is still due
	failure  error
	answers  int
	kind     activityKind
	refused  bool
	started  bool
}

func (r *stateRun) step(name string, effects []effect) {
	r.log = append(r.log, fmt.Sprintf("%s -> %v", name, kinds(effects)))
	for _, item := range effects {
		switch e := item.(type) {
		case respondEffect:
			r.answer(e.request, e.result, e.failure, nil)
		case finishEffect:
			r.answer(e.request, e.result, e.failure, e.activity)
		case admitEffect:
			r.start(e.activity)
			handle, err := daemon.NewACPInput("s", testwire.AttachmentToken, nil, "")
			if err != nil {
				r.t.Fatal(err)
			}
			e.activity.handle = handle
		case compactEffect:
			r.start(e.activity)
		case accountEffect:
			r.start(e.activity)
		case cancelEffect:
			r.cancels = append(r.cancels, e)
		}
	}
	if r.st.observation == lost {
		r.lost = true
	}
	r.check()
}

func (r *stateRun) answer(req request, result any, failure error, finished *activity) {
	model := r.requests[string(req.ID)]
	if model == nil {
		r.fail("answer for unknown request %s", req.ID)
	}
	model.answers++
	if response, ok := result.(sdk.PromptResponse); ok {
		model.result = &response
	}
	model.failure = failure
	model.finished = finished
}

func (r *stateRun) start(a *activity) {
	if r.lost {
		r.fail("activity %s started on a lost session", a.request.ID)
	}
	if r.config {
		r.fail("activity %s started during a configuration change", a.request.ID)
	}
	if len(r.inherited) > 0 {
		r.fail("activity %s started while inherited input %v was unsettled", a.request.ID, r.inherited)
	}
	for _, earlier := range r.started {
		model := r.requests[string(earlier.request.ID)]
		if model.answers == 0 || (model.finished == earlier && !r.written[earlier]) {
			r.fail("activity %s started while %s was still running", a.request.ID, earlier.request.ID)
		}
	}
	r.requests[string(a.request.ID)].started = true
	r.started = append(r.started, a)
}

func (r *stateRun) fail(format string, args ...any) {
	r.t.Helper()
	for _, line := range r.log {
		r.t.Log(line)
	}
	r.t.Fatalf(format, args...)
}

// busy is work the client has handed the session that has not ended: a
// request without its answer, or an inherited turn. A finished answer whose
// write is still due no longer holds the turn.
func (r *stateRun) busy() bool {
	if len(r.inherited) > 0 {
		return true
	}
	for _, model := range r.requests {
		if !model.refused && model.answers == 0 {
			return true
		}
	}
	return false
}

func (r *stateRun) check() {
	for id, model := range r.requests {
		if model.answers > 1 {
			r.fail("request %s answered %d times", id, model.answers)
		}
	}
	if r.busy() && r.st.configRefusal() == nil {
		r.fail("a busy session accepted a configuration change")
	}
}

func (r *stateRun) request(kind activityKind) {
	// A prompt arriving while another runs uncancelled and unanswered is
	// refused as busy; only a successor to a cancelled or ending prompt waits.
	running := r.current()
	// A compaction waits behind whatever runs while the queued slot is free.
	mustQueue := kind != promptActivity && !r.lost && !r.config && len(r.waiting()) == 0
	mustRefuse := kind == promptActivity && running != nil && running.kind != compactActivity && !r.cancelled[running] && r.requests[string(running.request.ID)].answers == 0
	r.next++
	req := request{ID: json.RawMessage(strconv.Itoa(r.next))}
	model := &modelRequest{kind: kind}
	r.requests[string(req.ID)] = model
	var effects []effect
	var refusal *rpcError
	switch kind {
	case promptActivity:
		effects, refusal = r.st.acceptPrompt(req, nil)
	case compactActivity:
		effects, refusal = r.st.acceptCompact(req)
	case signInActivity, signOutActivity:
		effects, refusal = r.st.acceptAccount(req, kind, "docs")
	}
	if refusal != nil {
		model.refused = true
		model.answers++
		if mustQueue {
			r.fail("local command %s refused with the queued slot free: %v", req.ID, refusal)
		}
	} else if mustRefuse {
		r.fail("prompt %s accepted while prompt %s ran", req.ID, running.request.ID)
	}
	r.step(fmt.Sprintf("accept %s kind %d refused=%v", req.ID, kind, refusal != nil), effects)
}

// current is the newest started activity the reducer still holds.
func (r *stateRun) current() *activity {
	if r.st.active != nil && len(r.started) > 0 && r.started[len(r.started)-1] == r.st.active {
		return r.st.active
	}
	return nil
}

// stale is any started activity, so reports for finished ones occur too.
func (r *stateRun) pick(label string) *activity {
	if len(r.started) == 0 {
		return nil
	}
	return rapid.SampledFrom(r.started).Draw(r.t, label)
}

func (r *stateRun) waiting() []string {
	var ids []string
	for id, model := range r.requests {
		if !model.refused && model.answers == 0 && !model.started {
			ids = append(ids, id)
		}
	}
	return ids
}

func TestSessionStateKeepsOneActivityAndAnswersEachRequestOnce(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		r := &stateRun{t: t, requests: map[string]*modelRequest{}, written: map[*activity]bool{}, submitted: map[*activity]bool{}, turns: map[*activity]string{}, cancelled: map[*activity]bool{}}
		// Inputs inherited from an earlier attachment: none, one waiting,
		// one running, or one running with another waiting behind it.
		r.inherited = map[string]bool{}
		switch rapid.IntRange(0, 3).Draw(t, "inherited inputs") {
		case 1:
			r.inherited["old"] = false
		case 2:
			r.inherited["old"] = true
			r.st.turn = "old"
		case 3:
			r.inherited["old"], r.inherited["older"] = true, false
			r.st.turn = "old"
		}
		for id := range r.inherited {
			r.st.inherited = append(r.st.inherited, id)
		}
		outcomes := []daemon.TurnOutcome{daemon.OutcomeCompleted, daemon.OutcomeInterrupted, daemon.OutcomeFailed}
		receipts := []string{"cancelled", "not_pending", "interrupt_requested", "shared_running", "error"}
		steps := rapid.IntRange(1, 30).Draw(t, "steps")
		for range steps {
			switch rapid.IntRange(0, 15).Draw(t, "op") {
			case 0, 1:
				r.request(promptActivity)
			case 2:
				r.request(compactActivity)
			case 3:
				waiting := r.waiting()
				// A running compaction is answered at once too: the daemon
				// cannot stop one.
				if a := r.current(); a != nil && a.kind == compactActivity && a.phase != activityFinishing {
					waiting = append(waiting, string(a.request.ID))
				}
				if a := r.current(); a != nil {
					r.cancelled[a] = true
				}
				effects := r.st.cancel()
				r.step("cancel", effects)
				for _, id := range waiting {
					if model := r.requests[id]; model.answers != 1 || model.result == nil || model.result.StopReason != sdk.StopReasonCancelled {
						r.fail("cancel left waiting request %s without a cancelled answer", id)
					}
				}
			case 4:
				if a := r.pick("submitted"); a != nil && a.kind == promptActivity {
					var err error
					switch rapid.IntRange(0, 3).Draw(t, "submission") {
					case 1:
						err = &daemon.UncertainOutcomeError{}
					case 2:
						err = &daemon.APIError{Code: "invalid_request", StatusCode: 400}
					case 3:
						err = &daemon.APIError{Code: "daemon_unavailable", StatusCode: 503}
					}
					r.submitted[a] = true
					r.step(fmt.Sprintf("submitted %s err=%v", a.request.ID, err), r.st.submitted(a, err))
				}
			case 5:
				if a := r.pick("joined"); a != nil && a.handle != nil {
					turn := "turn-" + string(a.request.ID)
					r.turns[a] = turn
					r.step("join "+turn, r.st.turnMembership(turn, []string{a.handle.ID()}))
				}
			case 6:
				r.step("stray turn", r.st.turnMembership("stray", []string{"stray-input"}))
			case 7:
				if a := r.pick("ended"); a != nil && r.turns[a] != "" {
					outcome := rapid.SampledFrom(outcomes).Draw(t, "outcome")
					r.step(fmt.Sprintf("end %s %v", r.turns[a], outcome), r.st.turnCompleted(r.turns[a], []string{a.handle.ID()}, outcome))
				}
			case 8:
				if len(r.cancels) > 0 {
					c := rapid.SampledFrom(r.cancels).Draw(t, "cancel receipt")
					result := rapid.SampledFrom(receipts).Draw(t, "receipt")
					// The daemon settles only an input that has not joined a
					// turn; one already running is interrupted instead.
					if joined, inherited := r.inherited[c.id]; inherited && joined && result == "cancelled" {
						result = "interrupt_requested"
					}
					var err error
					if result == "error" {
						err = errors.New("cancel failed")
					}
					if c.activity == nil && result == "cancelled" {
						delete(r.inherited, c.id)
					}
					r.step(fmt.Sprintf("receipt %s %s", c.id, result), r.st.cancelled(c.id, c.activity, err, protocol.InputCancellation{Result: result}))
				}
			case 9:
				if a := r.pick("written"); a != nil {
					if model := r.requests[string(a.request.ID)]; model.finished == a {
						r.written[a] = true
						r.step("written "+string(a.request.ID), r.st.responseWritten(a))
					}
				}
			case 10:
				if a := r.pick("compacted"); a != nil && a.kind == compactActivity {
					var err error
					result := daemon.CompactionResult{}
					switch rapid.IntRange(0, 2).Draw(t, "compaction") {
					case 1:
						err = errors.New("compaction refused")
					case 2:
						result.Failure = &protocol.SafeReason{Code: "too_short", Detail: "too short"}
					}
					r.step("compacted "+string(a.request.ID), r.st.completeCompact(a, result, err, "s", true))
				}
			case 11:
				r.step("lost", r.st.markLost("test"))
			case 12:
				if !r.config && r.st.configRefusal() == nil {
					r.config = true
					r.st.beginConfig()
					r.step("begin config", nil)
				}
			case 14:
				r.request(rapid.SampledFrom([]activityKind{signInActivity, signOutActivity}).Draw(t, "account"))
			case 15:
				if a := r.pick("signed in"); a != nil && a.kind.isAccount() {
					r.step("signed in "+string(a.request.ID), r.st.completeAccount(a, chunkOf(updateAgentChunk, "answer", "link")))
					if model := r.requests[string(a.request.ID)]; r.cancelled[a] && model.result != nil && model.result.StopReason != sdk.StopReasonCancelled {
						r.fail("cancelled sign-in %s answered %s", a.request.ID, model.result.StopReason)
					}
				}
			case 13:
				if r.config {
					r.config = false
					r.step("end config", r.st.endConfig(rapid.Bool().Draw(t, "closed")))
				}
				for _, id := range slices.Sorted(maps.Keys(r.inherited)) {
					joined := r.inherited[id]
					switch {
					case !joined && r.st.turn == "" && rapid.Bool().Draw(t, "inherited joins"):
						r.inherited[id] = true
						r.step("inherited joins "+id, r.st.turnMembership(id, []string{id}))
					case joined && rapid.Bool().Draw(t, "inherited ends"):
						delete(r.inherited, id)
						r.step("inherited ends "+id, r.st.turnCompleted(id, []string{id}, daemon.OutcomeCompleted))
					}
				}
			}
		}
		r.drain()
	})
}

// drain plays a cooperative daemon until nothing is left: the end state must
// have answered every request exactly once.
func (r *stateRun) drain() {
	if r.config {
		r.config = false
		r.step("end config", r.st.endConfig(false))
	}
	for _, id := range slices.Sorted(maps.Keys(r.inherited)) {
		joined := r.inherited[id]
		delete(r.inherited, id)
		if joined {
			r.step("inherited ends "+id, r.st.turnCompleted(id, []string{id}, daemon.OutcomeCompleted))
		} else {
			r.step("inherited cancelled "+id, r.st.cancelled(id, nil, nil, protocol.InputCancellation{Result: "cancelled"}))
		}
	}
	for range 100 {
		a := r.st.active
		if a == nil {
			break
		}
		switch {
		case a.kind == compactActivity:
			r.step("compacted "+string(a.request.ID), r.st.completeCompact(a, daemon.CompactionResult{}, nil, "s", true))
		case a.kind.isAccount() && a.phase != activityFinishing:
			r.step("signed in "+string(a.request.ID), r.st.completeAccount(a, chunkOf(updateAgentChunk, "answer", "link")))
		case a.phase == activityFinishing:
			r.written[a] = true
			r.step("written "+string(a.request.ID), r.st.responseWritten(a))
		case a.handle == nil:
			r.fail("active prompt %s has no handle", a.request.ID)
		case a.phase == activityPending:
			r.step("submitted "+string(a.request.ID), r.st.submitted(a, nil))
		default:
			turn := r.st.turn
			if turn == "" {
				turn = "turn-" + string(a.request.ID)
				r.step("join "+turn, r.st.turnMembership(turn, []string{a.handle.ID()}))
			}
			r.step("end "+turn, r.st.turnCompleted(turn, []string{a.handle.ID()}, daemon.OutcomeCompleted))
		}
	}
	for id, model := range r.requests {
		if model.answers != 1 {
			r.fail("request %s answered %d times at the end (lost=%v, active=%v, queued=%v)", id, model.answers, r.lost, r.st.active != nil, r.st.queued != nil)
		}
	}
}
