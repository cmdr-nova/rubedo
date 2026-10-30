package daemon

import (
	"context"
	"encoding/json"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

func NewACPInput(session, token string, blocks []json.RawMessage) (*OperationHandle, error) {
	id, err := operationID()
	if err != nil {
		return nil, err
	}
	payload, err := json.Marshal(protocol.ACPPromptInputRequest{Kind: "acp_prompt", Blocks: blocks})
	if err != nil {
		return nil, err
	}
	handle := &OperationHandle{id: id, kind: "acp_prompt", sessionID: session}
	handle.operation = operation{Name: "admit ACP input", Body: json.RawMessage(payload), Headers: http.Header{"Albedo-Attachment-Token": {token}}, Policy: receiptRecovery, Handle: handle, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutInputRequestWithBody(base, session, id, &protocol.PutInputParams{AlbedoAttachmentToken: &token}, "application/json", body)
	}}
	return handle, nil
}

// CreateACPSession replays the exact creation request when its acknowledgement is lost.
func CreateACPSession(ctx context.Context, conn *Connection, token string, request protocol.ACPSessionRequest) (string, error) {
	id, err := operationID()
	if err != nil {
		return "", err
	}
	payload, err := json.Marshal(request)
	if err != nil {
		return "", err
	}
	handle := &OperationHandle{id: id, kind: "creation", sessionID: id}
	op := operation{Name: "create ACP session", Body: json.RawMessage(payload), Handle: handle, Headers: http.Header{"Albedo-Attachment-Token": {token}, "If-None-Match": {"*"}}, Policy: receiptRecovery, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCreateSessionRequestWithBody(base, id, &protocol.CreateSessionParams{IfNoneMatch: "*", AlbedoAttachmentToken: &token}, "application/json", body)
	}}
	handle.operation = op
	for range 2 {
		err = executeMutation(ctx, conn, op, []int{200, 201}, func(_ []byte, _ int) error { return nil })
		if err == nil {
			return id, nil
		}
		if _, ok := err.(*UncertainOutcomeError); !ok {
			return "", err
		}
	}
	return "", err
}
func AttachACP(ctx context.Context, conn *Connection, id, token string, request protocol.ACPAttachRequest) (protocol.ACPAttachment, error) {
	var result protocol.ACPAttachment
	err := executeMutation(ctx, conn, operation{Name: "attach ACP", Body: request, Policy: noRecovery, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewAttachACPSessionRequestWithBody(base, id, &protocol.AttachACPSessionParams{AlbedoAttachmentToken: token}, "application/json", body)
	}}, []int{200}, func(data []byte, _ int) error { return decodeRequired(data, &result) })
	return result, err
}
func RenewACP(ctx context.Context, conn *Connection, id, token string) error {
	return executeMutation(ctx, conn, operation{Name: "renew ACP", Body: struct{}{}, Policy: noRecovery, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewRenewACPSessionRequestWithBody(base, id, &protocol.RenewACPSessionParams{AlbedoAttachmentToken: token}, "application/json", body)
	}}, []int{204}, func(_ []byte, _ int) error { return nil })
}
func ReleaseACP(ctx context.Context, conn *Connection, id, token string) error {
	return executeMutation(ctx, conn, operation{Name: "release ACP", Policy: noRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewReleaseACPSessionRequest(base, id, &protocol.ReleaseACPSessionParams{AlbedoAttachmentToken: token})
	}}, []int{204}, func(_ []byte, _ int) error { return nil })
}

func SelectACPModel(ctx context.Context, conn *Connection, id, token string, selection ModelSelectionRequest) error {
	headers, err := observedHeaders(selection.ETag)
	if err != nil {
		return err
	}
	headers.Set("Albedo-Attachment-Token", token)
	_, err = patchSessionWithHeaders(ctx, conn, id, headers, map[string]any{"model": selection.Model, "provider_profile": selection.Provider})
	return err
}
func (c *ChatClient) SeedCursor(cursor protocol.Cursor) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.afterSeq = cursor.Sequence
	c.afterGeneration = cursor.Generation
}
func (c *ChatClient) CancelInput(ctx context.Context, id, token string) (protocol.InputCancellation, error) {
	var result protocol.InputCancellation
	params := &protocol.CancelInputParams{}
	if token != "" {
		params.AlbedoAttachmentToken = &token
	}
	err := executeMutation(ctx, c.conn, operation{Name: "cancel input", Body: struct{}{}, Policy: noRecovery, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCancelInputRequestWithBody(base, c.agentID, id, params, "application/json", body)
	}}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &result); err != nil {
			return err
		}
		if result.Input.ID != id {
			return fieldError("input identity")
		}
		switch result.Result {
		case "cancelled", "interrupt_requested", "shared_running", "not_pending":
		default:
			return fieldError("cancellation result")
		}
		return validInput(result.Input)
	})
	return result, err
}

// OutputBoundaries exposes byte counts for reset reconciliation, never content.
func (s Session) OutputBoundaries() []protocol.ACPOutputBoundary {
	boundaries := make([]protocol.ACPOutputBoundary, 0, len(s.wire.ActiveOutput))
	for _, output := range s.wire.ActiveOutput {
		boundaries = append(boundaries, protocol.ACPOutputBoundary{LiveID: output.MessageID, UTF8Bytes: output.Bytes})
	}
	return boundaries
}

// ListACPSessions reads one server-filtered page without acquiring attachments.
func ListACPSessions(ctx context.Context, conn *Connection, cwd, cursor *string) (protocol.SessionPage, error) {
	params := protocol.ListSessionsParams{Acp: new(true), Workspace: cwd, Limit: new(int64(50)), Next: cursor}
	var page protocol.SessionPage
	err := executeRead(ctx, conn, operation{Name: "list ACP sessions", Policy: readRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewListSessionsRequest(base, &params)
	}}, func(data []byte) error { return decodeRequired(data, &page) })
	return page, err
}

// ACPHistory reads rows in ascending order and hydrates the returned page.
// It excludes rows beyond the captured history cutoff and rejects invalid progress.
func ACPHistory(ctx context.Context, conn *Connection, session string, after, cutoff int64) ([]StreamEvent, int64, error) {
	wire, err := readHistory(ctx, conn, session, protocol.GetHistoryParams{After: &after, Limit: new(int64(100))})
	if err != nil {
		return nil, after, err
	}
	rows := []protocol.HistoryEntry{}
	position := after
	seen := map[string]bool{}
	for _, row := range wire.Items {
		if row.Position <= after || row.Position < position || seen[row.ID] {
			return nil, after, fieldError("ascending history position")
		}
		if row.Position > cutoff {
			break
		}
		seen[row.ID] = true
		rows = append(rows, row)
		position = row.Position
	}
	if wire.Newer == nil && wire.HighWater >= cutoff {
		position = cutoff
	}
	if position == after && after < cutoff {
		return nil, after, fieldError("history cutoff unavailable")
	}
	entries, err := decodeHistoryEntries(rows)
	if err != nil {
		return nil, after, err
	}
	entries, err = hydrateHistory(ctx, conn, session, entries)
	if err != nil {
		return nil, after, err
	}
	events, err := historyEvents(entries)
	return events, position, err
}
