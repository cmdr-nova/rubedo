package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

const completedActionTimeout = 200 * time.Second

type ReloadRequest struct{ Target string }

type SessionReloadResult struct {
	protocol.ReloadResult
}
type (
	KernelUpgradeResult protocol.KernelUpgradeResult
	KernelRestartResult protocol.KernelRestartResult
	CompactionResult    protocol.CompactionResult
)

func ReloadSession(ctx context.Context, conn *Connection, id string, request ReloadRequest) (SessionReloadResult, error) {
	var w protocol.ReloadResult
	err := executeMutation(ctx, conn, operation{Name: "reload session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewReloadSessionRequestWithBody(base, id, "application/json", body)
	}, Body: protocol.ReloadRequest{Target: optionalText(request.Target)}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		if err := decodeRequired(data, &w); err != nil {
			return err
		}
		if w.CachePolicy != nil && (w.CachePolicy.State != "refreshed" && w.CachePolicy.State != "failed" || (w.CachePolicy.State == "failed") != (w.CachePolicy.Failure != nil)) {
			return fieldError("cache policy reload outcome")
		}
		return nil
	})
	return SessionReloadResult{ReloadResult: w}, err
}

func (r SessionReloadResult) Message() string {
	var message strings.Builder
	base := "Reload completed."
	if r.Session != nil {
		if r.Session.State != "applied" {
			base = "Session reload " + r.Session.State + "."
		}
		if r.Session.RestartRequired {
			base += " Kernel restart required."
		}
		if r.Session.Failure != nil {
			base = r.Session.Failure.Detail
		}
	}
	message.WriteString(base)
	if r.Session != nil {
		for _, warning := range r.Session.Warnings {
			message.WriteByte(' ')
			message.WriteString(warning.Detail)
		}
	}
	for _, model := range r.Models {
		if model.Failure != nil {
			message.WriteByte(' ')
			message.WriteString(model.Failure.Detail)
		}
	}
	if r.CachePolicy != nil && r.CachePolicy.Failure != nil {
		message.WriteString(" Cache policy reload failed: ")
		message.WriteString(r.CachePolicy.Failure.Detail)
	}
	return message.String()
}

func UpgradeKernel(ctx context.Context, conn *Connection, id string) (KernelUpgradeResult, error) {
	var w protocol.KernelUpgradeResult
	err := executeMutation(ctx, conn, operation{Name: "upgrade kernel", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewUpgradeKernelRequestWithBody(base, id, "application/json", body)
	}, Body: struct{}{}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		return decodeRequired(data, &w)
	})
	return KernelUpgradeResult(w), err
}

func (r KernelUpgradeResult) Message() string {
	var message strings.Builder
	fmt.Fprintf(&message, "Kernel %s; %d background jobs stopped.", r.State, len(r.StoppedJobs))
	for _, warning := range r.Warnings {
		message.WriteByte(' ')
		message.WriteString(warning.Detail)
	}
	if r.Failure != nil {
		message.WriteByte(' ')
		message.WriteString(r.Failure.Detail)
	}
	return message.String()
}

func RestartKernel(ctx context.Context, conn *Connection, id string) (KernelRestartResult, error) {
	var w protocol.KernelRestartResult
	err := executeMutation(ctx, conn, operation{Name: "restart kernel", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewRestartKernelRequestWithBody(base, id, "application/json", body)
	}, Body: struct{}{}, Policy: noRecovery, Timeout: completedActionTimeout}, []int{200}, func(data []byte, _ int) error {
		return decodeRequired(data, &w)
	})
	return KernelRestartResult(w), err
}

func (r KernelRestartResult) Message() string {
	return fmt.Sprintf("Kernel restarted; %d background jobs stopped, %d cells ended.", len(r.StoppedJobs), len(r.EndedCells))
}

func CompactSession(ctx context.Context, conn *Connection, id, strategy string) (CompactionResult, error) {
	return CompactSessionWithToken(ctx, conn, id, strategy, "")
}

type compactionClient struct{ session, token string }

type pendingCompaction struct {
	mu       sync.Mutex
	handle   *OperationHandle
	strategy string
}

// CompactSessionWithToken lets an ACP attachment holder compact its own session.
func CompactSessionWithToken(ctx context.Context, conn *Connection, id, strategy, token string) (CompactionResult, error) {
	ctx, cancel := context.WithTimeout(ctx, completedActionTimeout)
	defer cancel()
	key := compactionClient{id, token}
	pending, err := acquirePendingCompaction(conn, key)
	if err != nil {
		return CompactionResult{}, err
	}
	defer pending.mu.Unlock()
	resumed, err := ensurePendingCompactionHandle(conn, key, pending, strategy)
	if err != nil {
		return CompactionResult{}, err
	}
	handle := pending.handle
	if strategy != pending.strategy {
		return CompactionResult{}, fmt.Errorf("resolve compaction %s before changing its intent", handle.ID())
	}
	receipt, submitted, err := startOrResumeCompaction(ctx, conn, handle, resumed)
	if err != nil {
		if shouldClearPendingCompaction(submitted, err) {
			conn.compactions.CompareAndDelete(key, pending)
		}
		return CompactionResult{}, err
	}
	receipt, err = waitForCompactionReceipt(ctx, conn, handle, receipt)
	if err != nil {
		return CompactionResult{}, err
	}
	conn.compactions.CompareAndDelete(key, pending)
	if receipt.State == "interrupted" {
		return CompactionResult{}, fmt.Errorf("compaction %s was interrupted; inspect context before starting another action", handle.ID())
	}
	if receipt.Result == nil {
		return CompactionResult{}, fieldError("compaction result")
	}
	return CompactionResult(*receipt.Result), nil
}

func acquirePendingCompaction(conn *Connection, key compactionClient) (*pendingCompaction, error) {
	entry, _ := conn.compactions.LoadOrStore(key, &pendingCompaction{})
	pending, ok := entry.(*pendingCompaction)
	if !ok {
		return nil, errors.New("invalid pending compaction state")
	}
	if !pending.mu.TryLock() {
		return nil, errors.New("compaction is already being observed")
	}
	if active, loaded := conn.compactions.Load(key); !loaded || active != pending {
		pending.mu.Unlock()
		return nil, errors.New("compaction has already been observed")
	}
	return pending, nil
}

func ensurePendingCompactionHandle(conn *Connection, key compactionClient, pending *pendingCompaction, strategy string) (bool, error) {
	if pending.handle != nil {
		return true, nil
	}
	handle, err := NewCompaction(key.session, strategy, key.token)
	if err != nil {
		conn.compactions.CompareAndDelete(key, pending)
		return false, err
	}
	pending.handle = handle
	pending.strategy = strategy
	return false, nil
}

func startOrResumeCompaction(ctx context.Context, conn *Connection, handle *OperationHandle, resumed bool) (protocol.CompactionReceipt, bool, error) {
	if !resumed {
		receipt, err := SubmitCompaction(ctx, conn, handle)
		return receipt, true, err
	}
	receipt, err := ReadCompaction(ctx, conn, handle)
	if api, ok := errors.AsType[*APIError](err); ok && api.Code == "compaction_unknown" {
		receipt, err = SubmitCompaction(ctx, conn, handle)
		return receipt, true, err
	}
	return receipt, false, err
}

func shouldClearPendingCompaction(submitted bool, err error) bool {
	if !submitted {
		return false
	}
	_, uncertain := errors.AsType[*UncertainOutcomeError](err)
	return !uncertain && !IsOperationExpired(err)
}

func waitForCompactionReceipt(ctx context.Context, conn *Connection, handle *OperationHandle, receipt protocol.CompactionReceipt) (protocol.CompactionReceipt, error) {
	if receipt.State != "running" {
		return receipt, nil
	}
	receipt, err := waitForCompactionOverEvents(ctx, conn, handle, receipt)
	if err != nil {
		return protocol.CompactionReceipt{}, err
	}
	for delay := 200 * time.Millisecond; receipt.State == "running"; delay = min(2*time.Second, delay*2) {
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, ctx.Err())
		case <-timer.C:
		}
		receipt, err = ReadCompaction(ctx, conn, handle)
		if err != nil {
			return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, err)
		}
	}
	return receipt, nil
}

var errCompactionSettled = errors.New("compaction settled")

// waitForCompactionOverEvents rereads the receipt whenever the session's
// follow says the compaction may have changed. It returns the receipt as it
// stands when the follow cannot start or ends, and polling takes over.
func waitForCompactionOverEvents(ctx context.Context, conn *Connection, handle *OperationHandle, receipt protocol.CompactionReceipt) (protocol.CompactionReceipt, error) {
	targetURL := "/sessions/" + handle.sessionID + "/compactions/" + handle.id
	var readErr error
	_ = followEvents(ctx, conn, followCommand{Type: "session", SessionID: handle.sessionID, Tail: new(int64(0))}, nil, func(batch []byte) error {
		if !batchSignalsCompaction(batch, targetURL) {
			return nil
		}
		if receipt, readErr = ReadCompaction(ctx, conn, handle); readErr != nil {
			return readErr
		}
		if receipt.State != "running" {
			return errCompactionSettled
		}
		return nil
	})
	if readErr != nil {
		return protocol.CompactionReceipt{}, uncertainOperation(handle.operation, readErr)
	}
	return receipt, nil
}

func batchSignalsCompaction(raw []byte, targetURL string) bool {
	var wire struct {
		Events []struct {
			Type string          `json:"type"`
			Data json.RawMessage `json:"data"`
		} `json:"events"`
	}
	if json.Unmarshal(raw, &wire) != nil {
		return false
	}
	for _, event := range wire.Events {
		if event.Type == "reset" || event.Type == "failure" {
			return true
		}
		if event.Type != "invalidate" {
			continue
		}
		var data struct {
			Kind string `json:"kind"`
			URL  string `json:"url"`
		}
		if json.Unmarshal(event.Data, &data) == nil && data.Kind == "compaction" && data.URL == targetURL {
			return true
		}
	}
	return false
}

// NewCompaction freezes an identity and intent that can be retained across an
// uncertain response. SubmitCompaction may repeat only this same handle.
func NewCompaction(session, strategy, token string) (*OperationHandle, error) {
	id, err := operationID()
	if err != nil {
		return nil, err
	}
	params := &protocol.PutCompactionParams{}
	if token != "" {
		params.AlbedoAttachmentToken = &token
	}
	handle := &OperationHandle{id: id, sessionID: session, kind: "compaction", attachmentToken: token}
	handle.operation = operation{Name: "compact session", Body: protocol.CompactionRequest{Strategy: optionalText(strategy)}, Policy: noRecovery, Handle: handle, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutCompactionRequestWithBody(base, session, id, params, "application/json", body)
	}}
	return handle, nil
}

func ReadCompaction(ctx context.Context, conn *Connection, handle *OperationHandle) (protocol.CompactionReceipt, error) {
	var receipt protocol.CompactionReceipt
	if handle == nil || handle.kind != "compaction" {
		return receipt, errors.New("compaction handle required")
	}
	err := executeRead(ctx, conn, operation{Name: "read compaction", Policy: readRecovery, BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		params := &protocol.GetCompactionParams{AlbedoAttachmentToken: optionalText(handle.attachmentToken)}
		return protocol.NewGetCompactionRequest(base, handle.sessionID, handle.id, params)
	}}, func(data []byte) error { return decodeCompaction(data, handle, &receipt) })
	return receipt, err
}

func decodeCompaction(data []byte, handle *OperationHandle, receipt *protocol.CompactionReceipt) error {
	if err := decodeRequired(data, receipt); err != nil {
		return err
	}
	if receipt.ID != handle.id || receipt.SessionID != handle.sessionID {
		return fieldError("compaction identity")
	}
	switch receipt.State {
	case "running", "interrupted":
		if receipt.Result != nil {
			return fieldError("compaction result")
		}
	case "completed":
		if receipt.Result == nil {
			return fieldError("compaction result")
		}
	default:
		return fieldError("compaction state")
	}
	return nil
}

func SubmitCompaction(ctx context.Context, conn *Connection, handle *OperationHandle) (protocol.CompactionReceipt, error) {
	if handle == nil || handle.kind != "compaction" {
		return protocol.CompactionReceipt{}, errors.New("compaction handle required")
	}
	return executeReceipt(ctx, conn, handle, []int{200, 202}, func(data []byte, _ int) (protocol.CompactionReceipt, error) {
		var receipt protocol.CompactionReceipt
		err := decodeCompaction(data, handle, &receipt)
		return receipt, err
	}, func(ctx context.Context) (protocol.CompactionReceipt, bool, error) {
		receipt, err := ReadCompaction(ctx, conn, handle)
		return receipt, err == nil, err
	})
}

func (r CompactionResult) Message() string {
	message := "Context " + r.State + "."
	if r.Observation != nil {
		message += fmt.Sprintf(" %d entries evicted.", r.Observation.EvictedEntries)
	}
	if r.Failure != nil {
		message += " " + r.Failure.Detail
	}
	return message
}
