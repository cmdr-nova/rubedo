package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

type session struct {
	sessionState
	reconciler
	bufferFailure     error
	ctx               context.Context
	client            *daemon.ChatClient
	replayCancel      context.CancelFunc
	ready             <-chan struct{}
	adapter           *adapter
	stop              context.CancelFunc
	models            app.ACPModels
	compactionEnabled bool
	id                string
	cursor            protocol.Cursor
	buffered          []daemon.StreamEvent
	lease             protocol.ACPLease
	historyCutoff     int64
	bufferedBytes     int
	mu                sync.Mutex
	usage             usageState
}

func newSession(a *adapter, attachment protocol.ACPAttachment) *session {
	ctx, cancel := context.WithCancel(a.ctx)
	current := &session{
		adapter:       a,
		ctx:           ctx,
		stop:          cancel,
		id:            attachment.SessionID,
		cursor:        attachment.Cursor,
		client:        a.backend.Observer(attachment.SessionID, attachment.Cursor),
		lease:         attachment.Lease,
		historyCutoff: attachment.HistoryCutoff,
		reconciler:    newReconciler(),
	}
	current.inherited = slices.Clone(attachment.PendingInputIDs)
	if attachment.ActiveTurn != nil {
		current.turn = attachment.ActiveTurn.TurnID
		if attachment.ActiveTurn.AcpInputID != nil {
			current.inherited = append(current.inherited, *attachment.ActiveTurn.AcpInputID)
		}
	}
	for _, boundary := range attachment.OutputBoundaries {
		if len(boundary.LiveID) > maxReconciliationIDBytes {
			current.fail("observation_uncertain", "Output identity exceeds reconciliation limit")
			break
		}
		current.boundaries[boundary.LiveID] = boundary.UTF8Bytes
		current.limitReconciliation()
		if current.observation == uncertain {
			break
		}
	}
	current.limitReconciliation()
	return current
}
func (s *session) start() {
	ready := make(chan struct{})
	s.ready = ready
	var subscribed sync.Once
	go func() {
		err := s.client.StreamSubscribed(s.ctx, func(event daemon.StreamEvent) error {
			s.mu.Lock()
			defer s.mu.Unlock()
			return s.consumeLocked(event)
		}, func() { subscribed.Do(func() { close(ready) }) })
		if s.ctx.Err() == nil {
			s.mu.Lock()
			s.fail("observation_uncertain", fmt.Sprintf("Session stream ended: %v", err))
			s.mu.Unlock()
		}
	}()

	go func() {
		interval := time.Duration(s.lease.HeartbeatMs) * time.Millisecond
		if interval <= 0 {
			interval = 5 * time.Second
		}
		lease := time.Duration(s.lease.LeaseMs) * time.Millisecond
		renewed := time.Now()
		timer := time.NewTicker(interval)
		defer timer.Stop()
		for {
			select {
			case <-s.ctx.Done():
				return
			case <-timer.C:
				err := s.adapter.backend.Renew(s.ctx, s.id)
				if err == nil {
					renewed = time.Now()
					continue
				}
				// A transient failure is retried until the lease would have run
				// out; the daemon saying the attachment is gone ends it at once.
				api, refused := errors.AsType[*daemon.APIError](err)
				if (refused && api.Code == "attachment_lost") || time.Since(renewed) >= lease {
					s.mu.Lock()
					s.fail("attachment_lost", "The attachment was lost; resume the session")
					s.mu.Unlock()
					return
				}
			}
		}
	}()
}
func (s *session) prompt(message request, blocks []json.RawMessage) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if isCompactPrompt(blocks) {
		effects, refusal := s.sessionState.acceptCompact(message)
		if refusal != nil {
			s.adapter.respond(message.ID, nil, refusal)
			return
		}
		s.runEffects(effects)
		return
	}
	effects, refusal := s.sessionState.acceptPrompt(message, blocks)
	if refusal != nil {
		s.adapter.respond(message.ID, nil, refusal)
		return
	}
	s.runEffects(effects)
}

func (s *session) admit(a *activity) {
	handle, err := s.adapter.backend.Prepare(s.id, a.blocks)
	if err != nil {
		s.runEffects(s.sessionState.submitted(a, err))
		return
	}
	a.handle = handle
	s.runEffects([]effect{{kind: submitEffect, activity: a}})
}

func (s *session) cancelPrompt() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.runEffects(s.sessionState.cancel())
}

func (s *session) cancelInput(id string, a *activity) {
	go func() {
		receipt, err := s.adapter.backend.Cancel(s.ctx, s.id, id)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.sessionState.cancelled(id, a, err, receipt))
	}()
}

func removeID(ids []string, id string) []string {
	return slices.DeleteFunc(ids, func(value string) bool { return value == id })
}
func (s *session) fail(reason, message string) {
	s.runEffects(s.sessionState.markLost(reason, message))
}

func (s *session) finish(a *activity, reason string, failure error) {
	s.runEffects(s.sessionState.finish(a, reason, failure))
}

func (s *session) turnPendingLocked() bool {
	return s.sessionState.turnPending()
}

// compact runs a /compact command. Its deadline outlasts the daemon's action so
// the daemon's verdict, not a local timeout, reaches the editor.
func (s *session) compact(a *activity) {
	ctx, cancel := context.WithTimeout(s.ctx, 195*time.Second)
	defer cancel()
	result, err := s.adapter.backend.Compact(ctx, s.id)
	s.mu.Lock()
	defer s.mu.Unlock()
	enabled := s.compactionEnabled
	s.runEffects(s.sessionState.completeCompact(a, result, err, s.id, enabled))
}

// advertiseCommands tells the editor which provider commands this agent owns.
// An editor sends /compact only after seeing "compact" here.
func (s *session) advertiseCommands() {
	s.update(map[string]any{
		"sessionUpdate": "available_commands_update",
		"availableCommands": []any{map[string]any{
			"name":        "compact",
			"description": "Compact this session's context and keep a summary",
		}},
	})
}

// usageLocked queues usage. ACP requires a non-null size, so an absent window
// leaves the optional update unsent until a lookup succeeds.
func (s *session) usageLocked(info *daemon.Usage) {
	generation, fetch := s.usage.add(info)
	if s.usage.window.phase == windowKnown {
		s.emitUsage(s.usage.take())
	}
	if fetch {
		s.runEffects([]effect{{kind: fetchWindowEffect, generation: generation}})
	}
}

func (s *session) fetchContextWindow(generation int) {
	ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
	defer cancel()
	window, err := s.client.ContextWindow(ctx)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ctx.Err() != nil {
		return
	}
	var tokens *int
	if err == nil {
		tokens = window
	}
	s.emitUsage(s.usage.resolve(tokens, generation))
}

// emitUsage reports queued usage events in arrival order, clamped to the window.
func (s *session) emitUsage(pending []*daemon.Usage) {
	for _, info := range pending {
		used := 0
		switch {
		case info.PromptTokens != nil && *info.PromptTokens >= 0:
			used = *info.PromptTokens
		case info.TotalTokens != nil && *info.TotalTokens >= 0:
			used = *info.TotalTokens
		case info.Size != nil && info.Size.Tokens >= 0:
			used = info.Size.Tokens
		}
		size := s.usage.window.tokens
		if size > 0 && used > size {
			used = size
		}
		update := map[string]any{
			"sessionUpdate": "usage_update",
			"used":          used,
			"size":          size,
		}
		if info.Spent != nil && info.Spent.Usd >= 0 {
			currency := "USD"
			if info.Spent.Basis == daemon.BasisCounted {
				currency = "credits"
			}
			update["cost"] = map[string]any{"amount": info.Spent.Usd, "currency": currency}
		}
		s.update(update)
	}
}

func (s *session) invalidateContextWindowLocked() {
	s.usage.invalidate()
}

// compacted reports a completed daemon compaction as one ACP v1 entity. The
// client must have advertised compaction support. Replayed rows are skipped:
// a loaded session shows no past compaction boundaries.
func (s *session) compacted(event daemon.StreamEvent) {
	if !s.compactionEnabled || !event.Replayed && event.Sequence == 0 {
		return
	}
	id := s.compactionID(event)
	update := map[string]any{
		"sessionUpdate": "compaction_update",
		"compactionId":  id,
		"status":        "completed",
	}
	if summary := strings.TrimSpace(event.Summary); summary != "" {
		const maxSummary = 128 * 1024
		if len(summary) > maxSummary {
			summary = boundedText(summary, maxSummary) + "\n[albedo: compaction summary truncated]"
		}
		update["summary"] = []any{map[string]string{"type": "text", "text": summary}}
	}
	s.update(update)
}

// runEffects executes the IO a pure transition asked for. It runs with the
// session lock held; backend calls that can block are started as goroutines.
// compactionID keeps live and replayed boundaries unique within a session.
// The stream sequence restarts with a daemon generation; a transcript entry is
// durable across reloads.
func (s *session) compactionID(event daemon.StreamEvent) string {
	if event.Replayed {
		if event.EntryID != "" {
			return "acp-compaction-entry-" + event.EntryID
		}
		return "acp-compaction-position-" + strconv.FormatInt(event.Position, 10)
	}
	id := "acp-compaction-"
	if s.cursor.Generation != "" {
		id += s.cursor.Generation + "-"
	}
	return id + strconv.FormatInt(event.Sequence, 10)
}

func (s *session) runEffects(effects []effect) {
	for _, item := range effects {
		switch item.kind {
		case respondEffect:
			s.adapter.respond(item.request.ID, item.result, item.failure)
		case finishEffect:
			s.finishWithBarrier(item)
		case submitEffect:
			s.submit(item.activity)
		case admitEffect:
			s.admit(item.activity)
		case compactEffect:
			go s.compact(item.activity)
		case cancelEffect:
			s.cancelInput(item.id, item.activity)
		case diagnosticEffect:
			if s.adapter.diagnostics != nil {
				fmt.Fprintln(s.adapter.diagnostics, item.message)
			}
		case clearReconciliationEffect:
			s.clearReconciliation()
		case fetchWindowEffect:
			go s.fetchContextWindow(item.generation)
		case emitUpdateEffect:
			s.update(item.result.(map[string]any))
		}
	}
}

func (s *session) finishWithBarrier(item effect) {
	barrier, err := s.adapter.writer.enqueue(s.adapter.response(item.request.ID, item.result, item.failure), true)
	if err != nil {
		s.adapter.cancel()
		return
	}
	a := item.activity
	go func() {
		select {
		case <-barrier:
		case <-s.ctx.Done():
			return
		case <-s.adapter.writer.done:
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.sessionState.responseWritten(a))
	}()
}

func (s *session) submit(a *activity) {
	go func() {
		select {
		case <-s.ready:
		case <-s.ctx.Done():
			return
		}
		err := s.adapter.backend.Submit(s.ctx, a.handle)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.sessionState.submitted(a, err))
	}()
}

func (s *session) observe(event daemon.StreamEvent) {
	if s.ctx.Err() != nil || s.observation == uncertain || event.Replayed {
		return
	}
	for _, id := range []string{event.MessageID, event.EntryID, event.ProgressCallID} {
		if len(id) > maxReconciliationIDBytes {
			s.fail("observation_uncertain", "Output identity exceeds reconciliation limit")
			return
		}
	}
	defer s.limitReconciliation()
	if event.Type == daemon.EventReset {
		if s.reconcileReset(event.Snapshot) {
			return
		}
		s.fail("observation_uncertain", "The session stream reset; resume required")
		return
	}
	if event.Sequence > 0 {
		s.cursor.Sequence = event.Sequence
	}
	if event.SnapshotOrigin {
		return
	}
	// Usage and compaction are session-wide. They can arrive while idle or
	// after the prompt response is queued, so they precede both guards.
	if event.Type == daemon.EventUsage {
		s.usageLocked(event.Usage)
		return
	}
	if event.Type == daemon.EventCompacted {
		s.compacted(event)
		return
	}
	if s.active != nil && s.active.phase == activityFinishing {
		return
	}
	if s.active != nil && s.active.handle != nil && event.OperationID == s.active.handle.ID() && event.Receipt != nil && event.Receipt.Admission == "accepted" {
		s.runEffects(s.sessionState.admitted(s.active))
	}
	if event.Type == daemon.EventTurnMembership {
		s.runEffects(s.sessionState.turnMembership(event.TurnID, event.SubmissionIDs))
	}
	if s.turn == "" || event.TurnID != "" && event.TurnID != s.turn {
		return
	}
	switch event.Type {
	case daemon.EventText, daemon.EventThinking:
		if event.EntryID != "" {
			s.durableMessage(event)
			return
		}
		s.live[event.MessageID] = appendPrefix(s.live[event.MessageID], event.Text)
		if len(s.withheld) > 0 {
			// A later segment can belong to the same durable message as a captured
			// prefix. Hold it too until commit establishes the complete order.
			s.withheld[event.MessageID] = true
			return
		}
		kind := "agent_message_chunk"
		if event.Type == daemon.EventThinking {
			kind = "agent_thought_chunk"
		}
		s.chunk(kind, event.MessageID, event.Text)
	case daemon.EventMessage:
		s.durableMessage(event)
	case daemon.EventToolProgress:
		if event.Progress == nil {
			return
		}
		id := event.Progress.CallID
		switch s.tools[id] {
		case toolUnseen:
			s.announceTool(id, event.Progress.Name, event.Progress.Title)
		case toolAnnounced:
			s.update(map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "in_progress"})
		case toolCompleted:
			// Late progress cannot reopen a completed tool.
		}
	case daemon.EventTool:
		if event.ProgressCallID == "" || event.ToolStatus != "completed" && event.ToolStatus != "failed" {
			s.fail("observation_uncertain", "Missing durable tool outcome")
			return
		}
		s.finishTool(event)
	case daemon.EventError:
		reason := event.Code
		if reason == "" {
			reason = "turn_failed"
		}
		s.failure = problem(-32603, reason, event.Text)
	case daemon.EventRetry:
		s.failure = nil
	case daemon.EventCommitted:
		for _, id := range event.ReplacesLiveIDs {
			delete(s.live, id)
			delete(s.boundaries, id)
			delete(s.withheld, id)
		}
		if event.ReplacesAllLive {
			clear(s.live)
			clear(s.boundaries)
			clear(s.withheld)
		}
	case daemon.EventTurnCompleted:
		s.runEffects(s.sessionState.turnCompleted(event.TurnID, event.SubmissionIDs, event.Outcome))
	}
}
