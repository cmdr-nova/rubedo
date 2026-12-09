package daemon

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"
)

type (
	Activity = protocol.Activity
	Cursor   = protocol.Cursor
)

func validGeneration(generation string) bool {
	if len(generation) != 22 {
		return false
	}
	for i := range len(generation) {
		if !isGenerationByte(generation[i]) {
			return false
		}
	}
	return true
}

func isGenerationByte(c byte) bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-'
}

type AgentEvent struct {
	Type                              AgentEventType
	MailID                            string
	Session, From, To, FromName, Kind string
	Bytes                             int
	Running                           bool
	Cursor                            *Cursor
	Status                            *AgentStatus
	CurrentProgress                   []ToolProgress
	Activity                          *Activity
	SessionIDs                        []string
	ScopeDirty                        bool
}

// AgentEventType is what a collection stream event reports.
type AgentEventType string

const (
	AgentReady      AgentEventType = "ready"
	AgentReset      AgentEventType = "reset"
	AgentOverflow   AgentEventType = "overflow"
	AgentActivity   AgentEventType = "activity"
	AgentMail       AgentEventType = "mail"
	AgentInvalidate AgentEventType = "invalidate"
)

type AgentNode struct {
	Parent, Address *string
	Session         Session
	Name            string
	Depth           int
	Running, Closed bool
	Cursor          *Cursor
	Activity        Activity
	CurrentProgress []ToolProgress
}
type AgentsSnapshot struct {
	Root, FamilyRevision string
	Nodes                []AgentNode
}

func StreamAgents(ctx context.Context, conn *Connection, onBatch func([]AgentEvent) error) error {
	consumer := &agentStreamConsumer{first: true, onBatch: onBatch}
	err := scanEventStream(ctx, conn, operation{Name: "watch sessions", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewListSessionsRequest(base, nil)
	}, Policy: readRecovery}, streamLimits{requireSSE: true, lineBytes: 1048577}, func(scanner *bufio.Scanner) error {
		return scanSSEFrames(ctx, scanner, consumer.consumePayload)
	})
	return classifyStreamFailure(err)
}

type agentStreamConsumer struct {
	first   bool
	onBatch func([]AgentEvent) error
}

func (consumer *agentStreamConsumer) consumePayload(payload []byte) error {
	var wrapper struct {
		Events []json.RawMessage `json:"events"`
	}
	if err := decodeRequired(payload, &wrapper, "events"); err != nil {
		return streamFailure(StreamProtocol, err)
	}
	if wrapper.Events == nil || len(wrapper.Events) > 256 {
		return streamFailure(StreamProtocol, fieldError("collection batch"))
	}
	events, kinds, err := decodeAgentBatch(wrapper.Events)
	if err != nil {
		return streamFailure(StreamProtocol, err)
	}
	if err := consumer.validateBatchKinds(kinds); err != nil {
		return streamFailure(StreamProtocol, err)
	}
	if err := consumer.onBatch(events); err != nil {
		return streamFailure(StreamTerminal, err)
	}
	if len(kinds) == 1 && kinds[0] == "overflow" {
		return streamFailure(StreamTransient, errors.New("collection stream overflow; capture a fresh snapshot"))
	}
	return nil
}

func decodeAgentBatch(rawEvents []json.RawMessage) ([]AgentEvent, []string, error) {
	events := []AgentEvent{}
	kinds := []string{}
	for _, raw := range rawEvents {
		event, ok, err := decodeAgentEvent(raw)
		if err != nil {
			return nil, nil, err
		}
		var header struct {
			Type string `json:"type"`
		}
		_ = json.Unmarshal(raw, &header)
		kinds = append(kinds, header.Type)
		if ok {
			events = append(events, *event)
		}
	}
	return events, kinds, nil
}

func (consumer *agentStreamConsumer) validateBatchKinds(kinds []string) error {
	if consumer.first {
		if len(kinds) != 2 || kinds[0] != "ready" || kinds[1] != "reset" {
			return errors.New("collection stream requires ready and reset before snapshots")
		}
		consumer.first = false
		return nil
	}
	for _, kind := range kinds {
		if kind == "ready" || kind == "reset" {
			return fieldError("collection readiness")
		}
		if (kind == "overflow" || kind == "failure") && len(kinds) != 1 {
			return fieldError("terminal collection batch")
		}
	}
	return nil
}

func decodeAgentEvent(raw json.RawMessage) (*AgentEvent, bool, error) {
	var envelope struct {
		Type string          `json:"type"`
		Data json.RawMessage `json:"data"`
	}
	if err := decodeRequired(raw, &envelope, "type", "data"); err != nil {
		return nil, false, err
	}
	if envelope.Type == "" || envelope.Data == nil || string(envelope.Data) == "null" {
		return nil, false, fieldError("collection event")
	}
	event := &AgentEvent{Type: AgentEventType(envelope.Type)}
	var err error
	switch event.Type {
	case AgentReady, AgentOverflow:
	case AgentReset:
		err = decodeAgentResetEvent(envelope.Data)
	case AgentActivity:
		err = decodeAgentActivityEvent(envelope.Data, event)
	case AgentMail:
		err = decodeAgentMailEvent(envelope.Data, event)
	case AgentInvalidate:
		err = decodeAgentInvalidateEvent(envelope.Data, event)
	case "failure":
		return nil, false, decodeAgentFailureEvent(envelope.Data)
	default:
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return event, true, nil
}

func decodeAgentResetEvent(data json.RawMessage) error {
	var payload struct {
		Reason ResetReason `json:"reason"`
	}
	if err := decodeRequired(data, &payload, "reason"); err != nil {
		return err
	}
	if payload.Reason != ResetInitial {
		return fieldError("collection reset")
	}
	return nil
}

func decodeAgentMailEvent(data json.RawMessage, event *AgentEvent) error {
	var payload protocol.MailMetadata
	if err := decodeRequired(data, &payload); err != nil {
		return err
	}
	event.MailID = payload.MailID
	event.From = value(payload.SenderSessionID)
	event.To = payload.ReceiverSessionID
	event.FromName = value(payload.SenderLabel)
	event.Kind = payload.Kind
	event.Bytes = int(payload.Bytes)
	return nil
}

func decodeAgentInvalidateEvent(data json.RawMessage, event *AgentEvent) error {
	var payload struct {
		SessionIDs []string `json:"session_ids"`
		ScopeDirty bool     `json:"scope_dirty"`
	}
	if err := decodeRequired(data, &payload, "urls", "session_ids", "scope_dirty"); err != nil {
		return err
	}
	event.SessionIDs = payload.SessionIDs
	event.ScopeDirty = payload.ScopeDirty
	return nil
}

func decodeAgentFailureEvent(data json.RawMessage) error {
	var payload protocol.SafeReason
	if err := decodeRequired(data, &payload); err != nil {
		return err
	}
	return streamFailure(StreamTerminal, &APIError{Code: payload.Code, Message: payload.Detail})
}

func decodeAgentActivityEvent(data json.RawMessage, event *AgentEvent) error {
	var d struct {
		SessionID string                  `json:"session_id"`
		Cursor    Cursor                  `json:"cursor"`
		Status    protocol.SessionStatus  `json:"status"`
		Progress  []protocol.ToolProgress `json:"current_progress"`
		Activity  Activity                `json:"activity"`
	}
	if err := decodeRequired(data, &d, "session_id", "cursor", "status", "current_progress", "activity"); err != nil {
		return err
	}
	if d.SessionID == "" || !validGeneration(d.Cursor.Generation) || d.Cursor.Sequence < 0 || len(d.Progress) > maxActiveToolProgress {
		return fieldError("collection activity")
	}
	if err := validateSessionStatus(d.Status); err != nil {
		return err
	}
	if err := validateActivity(d.Activity); err != nil {
		return err
	}
	event.Session = d.SessionID
	event.Cursor = &d.Cursor
	status := statusValue(d.Status, protocol.Kernel{})
	event.Status = &status
	event.Running = status.Running
	event.Activity = &d.Activity
	event.CurrentProgress = []ToolProgress{}
	seen := map[string]bool{}
	for _, p := range d.Progress {
		if seen[p.CallID] {
			return fieldError("duplicate collection progress")
		}
		seen[p.CallID] = true
		progress, err := validateToolProgress(p)
		if err != nil || progress == nil {
			return fieldError("collection progress")
		}
		event.CurrentProgress = append(event.CurrentProgress, *progress)
	}
	return nil
}

func GetAgents(ctx context.Context, conn *Connection, id string) (AgentsSnapshot, error) {
	selected, err := GetSession(ctx, conn, id)
	if err != nil {
		return AgentsSnapshot{}, err
	}
	params := protocol.ListSessionsParams{Scope: new("all"), FamilyID: &selected.RootID, Limit: new(int64(200))}
	result := AgentsSnapshot{Root: selected.RootID, Nodes: []AgentNode{}}
	err = walkPages(func(next *string) (protocol.SessionPage, *string, error) {
		params.Next = next
		var page protocol.SessionPage
		pageErr := executeRead(ctx, conn, operation{Name: "read session family", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewListSessionsRequest(base, &params)
		}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &page, "family") })
		return page, page.Next, pageErr
	}, func(page protocol.SessionPage) error {
		if result.FamilyRevision != "" && page.Family.Revision != result.FamilyRevision {
			return &APIError{StatusCode: 409, Code: "family_changed", Message: "family changed while paging; refresh it"}
		}
		result.FamilyRevision = page.Family.Revision
		for _, row := range page.Items {
			session := summaryValue(row)
			session.FamilyRevision = result.FamilyRevision
			node := AgentNode{Parent: row.ParentID, Address: row.Address, Session: session, Name: session.Title, Depth: session.Depth, Running: session.Status.Running, Closed: session.Closed, Cursor: row.Cursor, Activity: row.Activity, CurrentProgress: []ToolProgress{}}
			for _, p := range row.CurrentProgress {
				progress, progressErr := validateToolProgress(p)
				if progressErr != nil || progress == nil {
					return fieldError("family progress")
				}
				node.CurrentProgress = append(node.CurrentProgress, *progress)
			}
			result.Nodes = append(result.Nodes, node)
		}
		return nil
	}, "family cursor")
	if err != nil {
		return result, err
	}
	return result, nil
}

func validateActivity(activity Activity) error {
	if activity.CurrentRequest != nil && (activity.CurrentRequest.InputID == "" || len([]rune(activity.CurrentRequest.Text)) > 512) {
		return fieldError("activity request")
	}
	if activity.LatestProgress != nil && len([]rune(*activity.LatestProgress)) > 512 {
		return fieldError("activity progress")
	}
	if len(activity.Lines) > 12 || activity.Lines == nil || activity.OutputScalars < 0 || activity.OutputUTF8Bytes < 0 || timestampMilliseconds(activity.ObservedAt) == nil {
		return fieldError("activity")
	}
	for _, line := range activity.Lines {
		if len(line.Text) > 1024 || utf8.RuneCountInString(line.Text) > 256 {
			return fieldError("activity line")
		}
		switch line.Kind {
		case "assistant", "thinking", "tool", "input", "note", "error":
		default:
			return fieldError("activity kind")
		}
	}
	return nil
}
