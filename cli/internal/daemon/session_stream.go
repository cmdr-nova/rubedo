package daemon

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"
)

type streamBatch struct {
	Generation string            `json:"generation"`
	Cursor     *int64            `json:"cursor"`
	Events     []json.RawMessage `json:"events"`
	Snapshot   json.RawMessage   `json:"snapshot"`
}

func (c *ChatClient) ResetStream() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.progressCallIDs = nil
	c.afterSeq = -1
	c.afterGeneration = ""
}

func streamFailure(kind StreamFailureKind, cause error) error {
	return &StreamError{Kind: kind, Cause: cause}
}

func classifyStreamFailure(err error) error {
	if err == nil {
		return nil
	}
	if _, ok := errors.AsType[*StreamError](err); ok {
		return err
	}
	if api, ok := errors.AsType[*APIError](err); ok {
		kind := StreamTerminal
		if api.StatusCode == http.StatusRequestTimeout || api.StatusCode == http.StatusTooManyRequests || api.StatusCode >= http.StatusInternalServerError {
			kind = StreamTransient
		}
		return streamFailure(kind, err)
	}
	if errors.Is(err, bufio.ErrTooLong) {
		return streamFailure(StreamProtocol, err)
	}
	if _, ok := errors.AsType[net.Error](err); ok {
		return streamFailure(StreamTransient, err)
	}
	if isConnectionError(err) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return streamFailure(StreamTransient, err)
	}
	return streamFailure(StreamTerminal, err)
}

func (c *ChatClient) Stream(ctx context.Context, tail int, onEvent func(StreamEvent) error) error {
	return c.StreamWithProgress(ctx, tail, onEvent, nil)
}

func (c *ChatClient) StreamWithProgress(ctx context.Context, tail int, onEvent func(StreamEvent) error, onBatchConsumed func()) error {
	return c.streamSubscribed(ctx, tail, onEvent, onBatchConsumed, nil)
}

// StreamSubscribed calls subscribed after the response is accepted and before
// it consumes stream events.
func (c *ChatClient) StreamSubscribed(ctx context.Context, onEvent func(StreamEvent) error, subscribed func()) error {
	return c.streamSubscribed(ctx, 0, onEvent, nil, subscribed)
}

// StreamReady signals readiness after the first validated batch is consumed.
func (c *ChatClient) StreamReady(ctx context.Context, onEvent func(StreamEvent) error, ready func()) error {
	return c.streamSubscribed(ctx, 0, onEvent, sync.OnceFunc(ready), nil)
}

func (c *ChatClient) streamSubscribed(ctx context.Context, tail int, onEvent func(StreamEvent) error, onBatchConsumed, subscribed func()) error {
	defer func() {
		if ctx.Err() != nil {
			c.ResetStream()
		}
	}()
	c.mu.Lock()
	after, generation := c.afterSeq, c.afterGeneration
	c.mu.Unlock()
	params := protocol.WatchSessionParams{Tail: new(int64(min(200, max(0, tail))))}
	if generation != "" {
		params.AfterGeneration = &generation
		params.AfterSeq = &after
	}
	err := scanEventStream(ctx, c.conn, operation{Name: "watch session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewWatchSessionRequest(base, c.agentID, &params)
	}, Policy: readRecovery}, streamLimits{requireSSE: true, lineBytes: 1048577, errorBytes: 65536}, func(scanner *bufio.Scanner) error {
		if subscribed != nil {
			subscribed()
		}
		return c.readStream(ctx, scanner, onBatchConsumed, onEvent)
	})
	return classifyStreamFailure(err)
}

// SSE framing is independent of network fragmentation and supports multiline data.
func scanSSEFrames(ctx context.Context, scanner *bufio.Scanner, consume func([]byte) error) error {
	var data strings.Builder
	for scanner.Scan() {
		if err := ctx.Err(); err != nil {
			return err
		}
		line := scanner.Text()
		if line == "" {
			if data.Len() > 0 {
				payload := strings.TrimSuffix(data.String(), "\n")
				if !utf8.ValidString(payload) {
					return streamFailure(StreamProtocol, errors.New("SSE data is not UTF-8"))
				}
				if err := consume([]byte(payload)); err != nil {
					return err
				}
				data.Reset()
			}
			continue
		}
		if after, ok := strings.CutPrefix(line, "data:"); ok {
			fragment := after
			fragment = strings.TrimPrefix(fragment, " ")
			if data.Len()+len(fragment)+1 > 1048577 {
				return streamFailure(StreamProtocol, errors.New("SSE frame exceeds the byte limit"))
			}
			data.WriteString(fragment)
			data.WriteByte('\n')
		}
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	if data.Len() != 0 {
		return io.ErrUnexpectedEOF
	}
	return nil
}

func (c *ChatClient) readStream(ctx context.Context, scanner *bufio.Scanner, onBatchConsumed func(), onEvent func(StreamEvent) error) error {
	return scanSSEFrames(ctx, scanner, func(payload []byte) error {
		return c.handleStreamBatch(ctx, payload, onBatchConsumed, onEvent)
	})
}

func (c *ChatClient) handleStreamBatch(ctx context.Context, payload []byte, onBatchConsumed func(), onEvent func(StreamEvent) error) error {
	var batch streamBatch
	if err := decodeRequired(payload, &batch, "generation", "cursor", "events"); err != nil {
		return streamFailure(StreamProtocol, err)
	}
	if !validGeneration(batch.Generation) || batch.Cursor == nil || *batch.Cursor < 0 || batch.Events == nil || len(batch.Events) > 256 {
		return streamFailure(StreamProtocol, fieldError("stream batch"))
	}
	var first sessionEventEnvelope
	if len(batch.Events) > 0 {
		if err := json.Unmarshal(batch.Events[0], &first); err != nil {
			return streamFailure(StreamProtocol, err)
		}
	}
	if first.Type == "failure" {
		return decodeFailureBatch(batch, first)
	}
	reset := first.Type == "reset"
	c.mu.Lock()
	previous, generation := c.afterSeq, c.afterGeneration
	c.mu.Unlock()
	sequence := previous
	var events []wireChatEvent
	var current []ToolProgress
	var outputs []protocol.ActiveOutput
	if reset {
		var err error
		sequence, events, current, outputs, err = c.decodeResetSnapshot(ctx, batch)
		if err != nil {
			return err
		}
	} else if batch.Snapshot != nil || generation == "" || generation != batch.Generation {
		return streamFailure(StreamProtocol, errors.New("initial or changed generation requires a snapshot reset"))
	}
	restoredEvents := len(events)
	sequence, events, err := c.decodeBatchEvents(ctx, batch, reset, sequence, events)
	if err != nil {
		return err
	}
	if sequence != *batch.Cursor {
		return streamFailure(StreamProtocol, errors.New("batch cursor does not cover its events"))
	}
	active, err := c.nextProgressCallIDs(current, events, reset)
	if err != nil {
		return streamFailure(StreamProtocol, err)
	}
	stage, err := stageActiveOutput(ctx, c.conn, outputs)
	if err != nil {
		if api, ok := errors.AsType[*APIError](err); ok && (api.StatusCode == http.StatusNotFound || api.StatusCode == http.StatusGone) {
			c.ResetStream()
			return streamFailure(StreamTransient, err)
		}
		return classifyStreamFailure(err)
	}
	if err := deliverBatchEvents(ctx, stage, events, reset, restoredEvents, onEvent); err != nil {
		return err
	}
	c.mu.Lock()
	c.progressCallIDs = active
	c.afterSeq = *batch.Cursor
	c.afterGeneration = batch.Generation
	c.mu.Unlock()
	if onBatchConsumed != nil {
		onBatchConsumed()
	}
	return nil
}

func decodeFailureBatch(batch streamBatch, first sessionEventEnvelope) error {
	if len(batch.Events) != 1 || batch.Snapshot != nil {
		return streamFailure(StreamProtocol, fieldError("failure batch"))
	}
	var reason protocol.SafeReason
	if err := json.Unmarshal(first.Data, &reason); err != nil || reason.Code == "" {
		return streamFailure(StreamProtocol, fieldError("failure reason"))
	}
	failure := &APIError{Code: reason.Code, Message: reason.Detail}
	if failure.DaemonRestarting() {
		// older daemons end streams this way while they shut down
		return streamFailure(StreamTransient, failure)
	}
	return streamFailure(StreamTerminal, failure)
}

func (c *ChatClient) decodeResetSnapshot(ctx context.Context, batch streamBatch) (int64, []wireChatEvent, []ToolProgress, []protocol.ActiveOutput, error) {
	snapshot, err := decodeSession(batch.Snapshot)
	if err != nil {
		return 0, nil, nil, nil, streamFailure(StreamProtocol, err)
	}
	if snapshot.ID != c.agentID || snapshot.wire.Cursor.Generation != batch.Generation {
		return 0, nil, nil, nil, streamFailure(StreamProtocol, fieldError("snapshot identity"))
	}
	var shellSnapshot struct {
		ShellCommands []ShellCommand `json:"shell_commands"`
	}
	if err = json.Unmarshal(batch.Snapshot, &shellSnapshot); err != nil || len(shellSnapshot.ShellCommands) > 32 {
		return 0, nil, nil, nil, streamFailure(StreamProtocol, fieldError("shell commands snapshot"))
	}
	for _, command := range shellSnapshot.ShellCommands {
		if err = validShellCommand(command); err != nil || command.HistorySeq != nil {
			return 0, nil, nil, nil, streamFailure(StreamProtocol, fieldError("shell command snapshot"))
		}
	}
	before := int64(0)
	if len(snapshot.wire.History.Items) > 0 {
		before = snapshot.wire.History.Items[0].Position
	}
	events := []wireChatEvent{{Type: EventReset, Before: before, More: snapshot.wire.History.Older != nil, Snapshot: &snapshot, ShellCommands: shellSnapshot.ShellCommands, SideQuestion: snapshot.SideQuestion}}
	decoded, err := decodeHistoryEntries(snapshot.wire.History.Items)
	if err != nil {
		return 0, nil, nil, nil, streamFailure(StreamProtocol, err)
	}
	hydrated, err := hydrateHistory(ctx, c.conn, c.agentID, decoded)
	if err != nil {
		return 0, nil, nil, nil, streamFailure(StreamTransient, err)
	}
	history, err := historyEvents(hydrated)
	if err != nil {
		return 0, nil, nil, nil, streamFailure(StreamProtocol, err)
	}
	for _, event := range history {
		events = append(events, wireChatEvent{StreamEvent: event})
	}
	events = append(events, wireChatEvent{Type: EventUsage, Usage: usageValue(snapshot.wire.Usage), Replayed: true, EndsIdleHistory: snapshot.Status.Idle})
	var current []ToolProgress
	for _, progress := range snapshot.wire.CurrentProgress {
		parsed, err := validateToolProgress(progress)
		if err != nil || parsed == nil {
			return 0, nil, nil, nil, streamFailure(StreamProtocol, fieldError("current progress"))
		}
		current = append(current, *parsed)
		events = append(events, wireChatEvent{Type: EventToolProgress, Progress: parsed})
	}
	return snapshot.wire.Cursor.Sequence, events, current, snapshot.wire.ActiveOutput, nil
}

func (c *ChatClient) decodeBatchEvents(ctx context.Context, batch streamBatch, reset bool, sequence int64, events []wireChatEvent) (int64, []wireChatEvent, error) {
	for index, raw := range batch.Events {
		var envelope sessionEventEnvelope
		if err := decodeRequired(raw, &envelope, "type", "data"); err != nil {
			return 0, nil, streamFailure(StreamProtocol, err)
		}
		if reset && index == 0 {
			decoded, ok, err := decodeChatEvent(raw)
			if err != nil {
				return 0, nil, streamFailure(StreamProtocol, err)
			}
			if !ok {
				return 0, nil, streamFailure(StreamProtocol, fieldError("reset event"))
			}
			events[0].Reset = decoded.Reset
			continue
		}
		if envelope.Type == "reset" || envelope.Type == "failure" || envelope.Sequence == nil || *envelope.Sequence != sequence+1 {
			return 0, nil, streamFailure(StreamProtocol, errors.New("stream events are not contiguous"))
		}
		sequence = *envelope.Sequence
		event, keep, err := decodeChatEnvelope(envelope, len(raw), &eventContentReader{ctx: ctx, conn: c.conn, session: c.agentID})
		if err != nil {
			if api, ok := errors.AsType[*APIError](err); ok && api.Code == "history_publication_failed" {
				c.ResetStream()
				return 0, nil, streamFailure(StreamTransient, err)
			}
			if _, ok := errors.AsType[*StreamError](err); ok {
				return 0, nil, err
			}
			return 0, nil, streamFailure(StreamProtocol, err)
		}
		if keep {
			events = append(events, *event)
		}
	}
	return sequence, events, nil
}

func deliverBatchEvents(ctx context.Context, stage *activeOutputStage, events []wireChatEvent, reset bool, restoredEvents int, onEvent func(StreamEvent) error) error {
	defer stage.close()
	prefixDelivered := !reset
	for index, event := range events {
		if !prefixDelivered && index == restoredEvents {
			if err := stage.deliver(ctx, onEvent); err != nil {
				return streamFailure(StreamTerminal, err)
			}
			prefixDelivered = true
		}
		event.SnapshotOrigin = reset && index < restoredEvents
		if err := onEvent(event.StreamEvent); err != nil {
			return streamFailure(StreamTerminal, err)
		}
	}
	if !prefixDelivered {
		if err := stage.deliver(ctx, onEvent); err != nil {
			return streamFailure(StreamTerminal, err)
		}
	}
	return nil
}

func (c *ChatClient) nextProgressCallIDs(snapshot []ToolProgress, events []wireChatEvent, reset bool) (map[string]struct{}, error) {
	active := map[string]struct{}{}
	if reset {
		for _, progress := range snapshot {
			if _, ok := active[progress.CallID]; ok {
				return nil, errors.New("duplicate progress call")
			}
			active[progress.CallID] = struct{}{}
		}
	} else {
		c.mu.Lock()
		for id := range c.progressCallIDs {
			active[id] = struct{}{}
		}
		c.mu.Unlock()
	}
	for _, event := range events {
		if event.Replayed {
			continue
		}
		switch event.Type {
		case EventRetry, EventUser, EventMessage, EventError, EventInterrupted, EventTurnCompleted:
			clear(active)
		case EventToolProgress:
			if event.Progress == nil {
				clear(active)
			} else {
				active[event.Progress.CallID] = struct{}{}
			}
		case EventTool:
			delete(active, event.ProgressCallID)
		case EventReset, EventText, EventTurnMembership, EventThinking, EventNote, EventCompacted, EventUsage, EventKernel, EventGlances, EventInvalidate, EventCommitted, EventShellCommand, EventSideQuestion:
		}
		if len(active) > maxActiveToolProgress {
			return nil, errors.New("too many active progress calls")
		}
	}
	if len(active) > maxActiveToolProgress {
		return nil, errors.New("too many active progress calls")
	}
	return active, nil
}
