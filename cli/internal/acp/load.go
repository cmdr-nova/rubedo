package acp

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

func (a *adapter) list(message request) {
	if a.v2 {
		var p struct {
			Archived *string `json:"archived"`
		}
		if json.Unmarshal(message.Params, &p) != nil || p.Archived != nil && *p.Archived != "exclude" && *p.Archived != "include" {
			a.respond(message.ID, nil, invalidParams("Unsupported archive filter"))
			return
		}
	}
	var params sdk.ListSessionsRequest
	if decodeParams(message.Params, &params) != nil || params.Cwd != nil && !filepath.IsAbs(*params.Cwd) {
		a.respond(message.ID, nil, invalidParams("cwd must be absolute"))
		return
	}
	if err := a.connectBackend(); err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	page, err := a.backend.List(a.ctx, params.Cwd, params.Cursor)
	if err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	summaries := sdk.ListSessionsResponse{Sessions: []sdk.SessionInfo{}}
	for _, row := range page.Items {
		summaries.Sessions = append(summaries.Sessions, sdk.SessionInfo{SessionId: sdk.SessionId(row.ID), Cwd: row.Workspace, Title: &row.Name, UpdatedAt: row.ActivityAt})
	}
	summaries.NextCursor = page.Next
	a.respond(message.ID, summaries, nil)
}

func (s *session) consumeLocked(event daemon.StreamEvent) error {
	if s.observation != buffering {
		s.observe(event)
		return nil
	}
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	if event.Type == daemon.EventReset {
		s.failBufferingLocked(uncertain("Session stream reset during load"))
		return s.bufferFailure
	}
	//nolint:musttag // daemon.StreamEvent is an internal event struct serialized only to bound in-memory buffer size
	encoded, err := json.Marshal(event)
	if err != nil {
		s.failBufferingLocked(err)
		return err
	}
	if s.bufferedBytes+len(encoded)+1 > maxUnsent {
		s.failBufferingLocked(problem(-32603, "load_buffer_overflow", "Live events exceeded 4 MiB during load"))
		return s.bufferFailure
	}
	s.bufferedBytes += len(encoded) + 1
	s.buffered = append(s.buffered, event)
	return nil
}

func (s *session) failBufferingLocked(err error) {
	if s.bufferFailure == nil {
		s.bufferFailure = err
	}
	if s.replayCancel != nil {
		s.replayCancel()
	}
}

func (s *session) load(message request) (failure error) {
	ctx, cancel := context.WithCancel(s.ctx)
	s.mu.Lock()
	s.replayCancel = cancel
	if s.bufferFailure != nil {
		cancel()
	}
	s.mu.Unlock()
	defer func() {
		cancel()
		s.mu.Lock()
		if s.bufferFailure != nil {
			failure = s.bufferFailure
		}
		s.mu.Unlock()
	}()

	timer := time.NewTimer(subscribeTimeout)
	defer timer.Stop()
	select {
	case <-s.ready:
	case <-timer.C:
		return problem(-32603, "session_stream_unavailable", "The session stream did not start; resume the session")
	case <-ctx.Done():
		return ctx.Err()
	}
	s.mu.Lock()
	lost, failure := s.observation == lost, s.failure
	s.mu.Unlock()
	if lost {
		if failure == nil {
			failure = uncertain(resumeForPrompt)
		}
		return failure
	}
	if err := s.replayHistory(ctx); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	if err := s.finishV2LoadLocked(ctx); err != nil {
		return err
	}
	s.adapter.respond(message.ID, s.configResult(configOptions(s.settings)), nil)
	s.announceWarningsLocked()
	return s.drainBufferedLocked()
}

func (s *session) replayHistory(ctx context.Context) error {
	cursor := daemon.ACPHistoryCursor{Done: s.historyCutoff == 0 || s.v2 && !s.replayV2}
	for !cursor.Done {
		events, next, err := s.adapter.backend.History(ctx, s.id, cursor, s.historyCutoff)
		if err != nil {
			return err
		}
		if !validHistoryProgress(cursor, next, s.historyCutoff) {
			return errors.New("invalid history replay progress")
		}
		if s.v2 {
			s.rememberV2UserInputs(events)
		}
		if err = s.replayPage(ctx, events); err != nil {
			return err
		}
		cursor = next
	}
	return nil
}

func validHistoryProgress(cursor, next daemon.ACPHistoryCursor, cutoff int64) bool {
	if next.Position < cursor.Position || next.Position > cutoff {
		return false
	}
	return next.Done || (next.Token != "" && next.Token != cursor.Token)
}

func (s *session) rememberV2UserInputs(events []daemon.StreamEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, event := range events {
		if event.Type == daemon.EventUser {
			s.rememberInput(event.OperationID)
		}
	}
}

func (s *session) finishV2LoadLocked(ctx context.Context) error {
	if !s.v2 {
		return nil
	}
	if s.replayV2 {
		s.update(map[string]any{"sessionUpdate": "replay_complete"})
	}
	info, err := s.client.SessionInfo(ctx)
	if err != nil {
		return err
	}
	s.publishTitle(info.Title)
	state := "idle"
	if s.turn != "" || len(s.inherited) > 0 {
		state = "running"
	}
	s.v2State(state, "")
	return nil
}

func (s *session) replay(event daemon.StreamEvent) error {
	if err := s.replayEventBody(event); err != nil {
		return err
	}
	s.limitReconciliation()
	if s.observation == lost {
		return s.failure
	}
	return s.adapter.writer.failure()
}

func (s *session) replayEventBody(event daemon.StreamEvent) error {
	switch event.Type {
	case daemon.EventUser:
		s.replayUserEvent(event)
	case daemon.EventMessage, daemon.EventText:
		s.chunk(updateAgentChunk, event.EntryID, event.Text)
	case daemon.EventThinking:
		s.chunk(updateThoughtChunk, event.EntryID, event.Text)
	case daemon.EventUsage:
		s.usageLocked(event.Usage)
	case daemon.EventCompacted:
		s.compacted(event)
	case daemon.EventTool:
		return s.replayToolEvent(event)
	case daemon.EventReset, daemon.EventRetry, daemon.EventError, daemon.EventInterrupted,
		daemon.EventTurnMembership, daemon.EventTurnCompleted, daemon.EventNote,
		daemon.EventToolProgress, daemon.EventKernel, daemon.EventGlances,
		daemon.EventInvalidate, daemon.EventCommitted, daemon.EventShellCommand, daemon.EventSideQuestion:
	}
	return nil
}

func (s *session) replayUserEvent(event daemon.StreamEvent) {
	if !event.Source.FromPerson() {
		return
	}
	id := event.EntryID
	if s.v2 && event.OperationID != "" {
		id = event.OperationID
	}
	s.chunk(updateUserChunk, id, event.Text)
}

func (s *session) replayToolEvent(event daemon.StreamEvent) error {
	if event.ProgressCallID == "" || !settled(event.ToolStatus) {
		return errors.New("invalid history tool identity or outcome")
	}
	s.finishTool(event)
	if s.turn == "" || event.TurnID != s.turn {
		delete(s.tools, event.ProgressCallID)
	}
	return nil
}

func (s *session) replayPage(ctx context.Context, events []daemon.StreamEvent) error {
	for _, event := range events {
		if err := s.replayEvent(ctx, event); err != nil {
			return err
		}
	}
	return nil
}

func (s *session) replayEvent(ctx context.Context, event daemon.StreamEvent) error {
	if s.v2 { // Pieces from one retained entry are consecutive.
		s.mu.Lock()
		clear(s.seenMessages)
		s.mu.Unlock()
	}
	for {
		piece := nextReplayPiece(&event)
		if err := s.replayPieceLocked(piece); err != nil {
			return err
		}
		if err := s.awaitReplayFlush(ctx); err != nil {
			return err
		}
		if event.Text == "" {
			return nil
		}
	}
}

func nextReplayPiece(event *daemon.StreamEvent) daemon.StreamEvent {
	piece := *event
	if event.Type == daemon.EventUser || event.Type == daemon.EventMessage || event.Type == daemon.EventText || event.Type == daemon.EventThinking {
		piece.Text = boundedText(event.Text, 128*1024)
		event.Text = event.Text[len(piece.Text):]
		return piece
	}
	event.Text = ""
	return piece
}

func (s *session) replayPieceLocked(piece daemon.StreamEvent) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	return s.replay(piece)
}

func (s *session) awaitReplayFlush(ctx context.Context) error {
	select {
	case <-s.adapter.writer.flush():
		return nil
	case <-s.adapter.writer.done:
		return errors.Join(errors.New("stdout writer stopped during load"), s.adapter.writer.failure())
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *session) pauseObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost && s.observation != disconnected {
		s.observation = buffering
	}
}

func (s *session) resumeObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.drainBufferedLocked(); err != nil {
		s.fail(err.Error())
	}
}

func (s *session) drainBufferedLocked() error {
	if s.observation == lost || s.observation == disconnected {
		return nil
	}
	s.observation = observing
	defer func() {
		s.buffered = nil
		s.bufferedBytes = 0
	}()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	for _, event := range s.buffered {
		s.observe(event)
	}
	s.refreshResources(0)
	return nil
}

// forInput runs in the session's ordered request queue. An idle editor may
// retain its stdio connection across a daemon restart without issuing a load.
func (a *adapter) forInput(id string) (*session, error) {
	prior := a.attached(id)
	if prior == nil {
		return nil, noSession(id)
	}
	if !prior.isDisconnected() {
		return prior, nil
	}
	return a.reconnectIdleSession(id, prior)
}

func (s *session) isDisconnected() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.observation == disconnected
}

func (a *adapter) reconnectIdleSession(id string, prior *session) (*session, error) {
	// Catalog is a recoverable read: it rediscovers the daemon before the
	// attachment mutation, which must go to the current endpoint exactly once.
	catalog, err := a.backend.Catalog(a.ctx)
	if err != nil {
		return nil, err
	}
	installed := false
	var current *session
	defer func() {
		if !installed {
			a.cleanupFailedReconnect(id, current)
		}
	}()
	attachment, err := a.backend.Resume(a.ctx, id, prior.cwd, prior.servers)
	if err != nil {
		return nil, err
	}
	if !idleAttachmentMatchesPrior(id, attachment, prior) {
		return nil, uncertain("Session history changed while disconnected; load the thread from the editor's history")
	}
	settings, err := a.backend.Refresh(a.ctx, id, catalog)
	if err != nil {
		return nil, err
	}
	current = a.buildReconnectedSession(attachment, prior, settings)
	current.start()
	if err := awaitReady(a.ctx, current.ready, uncertain("The session stream did not reconnect; load the thread from the editor's history")); err != nil {
		return nil, err
	}
	if err := current.finishReconnect(); err != nil {
		return nil, err
	}
	a.mu.Lock()
	a.sessions[id] = current
	a.mu.Unlock()
	installed = true
	return current, nil
}

func (a *adapter) cleanupFailedReconnect(id string, current *session) {
	if current != nil {
		current.stop()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = a.backend.Release(ctx, id)
}

func idleAttachmentMatchesPrior(id string, attachment protocol.ACPAttachment, prior *session) bool {
	return attachment.SessionID == id &&
		attachment.HistoryCutoff == prior.observedHistory &&
		attachment.ActiveTurn == nil &&
		len(attachment.PendingInputIDs) == 0 &&
		len(attachment.OutputBoundaries) == 0
}

func (a *adapter) buildReconnectedSession(attachment protocol.ACPAttachment, prior *session, settings app.ACPSettings) *session {
	current := newSession(a, attachment)
	current.cwd, current.servers = prior.cwd, prior.servers
	current.settings = settings
	current.compactionEnabled = prior.compactionEnabled
	current.notices = prior.notices
	current.planUpdates = prior.planUpdates
	current.v2 = prior.v2
	current.acceptedKeys = prior.acceptedKeys
	current.keyHistoryCutoff = prior.keyHistoryCutoff
	current.pauseObservation()
	// Wait for a complete initial batch so a reset or protocol error is
	// observed before this replacement can accept a mutation.
	if a.watch == nil {
		current.watch = current.client.StreamReady
	}
	return current
}

func awaitReady(ctx context.Context, ready <-chan struct{}, timeoutErr error) error {
	timer := time.NewTimer(subscribeTimeout)
	defer timer.Stop()
	select {
	case <-ready:
		return nil
	case <-timer.C:
		return timeoutErr
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *session) finishReconnect() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation == lost {
		return s.failure
	}
	s.announceWarningsLocked()
	if err := s.drainBufferedLocked(); err != nil {
		return err
	}
	if s.observation == lost {
		return s.failure
	}
	s.update(configChanged(configOptions(s.settings)))
	return nil
}
