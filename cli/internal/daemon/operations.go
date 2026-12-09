package daemon

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"reflect"
	"time"

	"albedo/cli/internal/daemon/protocol"

	"github.com/google/uuid"
)

// OperationHandle freezes the chosen resource ID and exact admission payload.
// Retries always use this same input or session resource.
type OperationHandle struct {
	id              string
	operation       operation
	kind            string
	sessionID       string
	attachmentToken string
	// kept on the handle. a retry puts the same upload ids again.
	uploads []upload
}

type upload struct {
	id    string
	image ImageAttachment
}

func (handle *OperationHandle) ID() string       { return handle.id }
func (handle *OperationHandle) IsCreation() bool { return handle.kind == "creation" }

func operationID() (string, error) {
	id, err := uuid.NewV7()
	if err != nil {
		return "", fmt.Errorf("create resource ID: %w", err)
	}
	return id.String(), nil
}

// a clip can be 20 MiB, which a remote daemon takes a while to receive.
const uploadTimeout = 2 * time.Minute

func messageUploads(images []ImageAttachment) ([]protocol.MessageImage, []upload, error) {
	named := make([]protocol.MessageImage, len(images))
	uploads := make([]upload, len(images))
	for i, image := range images {
		id, err := operationID()
		if err != nil {
			return nil, nil, err
		}
		named[i], err = json.Marshal(protocol.UploadReference{Upload: id})
		if err != nil {
			return nil, nil, err
		}
		uploads[i] = upload{id: id, image: image}
	}
	return named, uploads, nil
}

// a repeat of an id with the same bytes is fine. a retry can resend.
func putUploads(ctx context.Context, conn *Connection, session string, uploads []upload) error {
	for _, item := range uploads {
		data, err := base64.StdEncoding.DecodeString(item.image.Data)
		if err != nil {
			return fmt.Errorf("attachment is not base64: %w", err)
		}
		err = executeMutation(ctx, conn, operation{Name: "upload attachment", Body: rawBody(data), Policy: authRecovery, Timeout: uploadTimeout, BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewPutUploadRequestWithBody(base, session, item.id, string(item.image.MimeType), body)
		}}, []int{http.StatusOK}, func([]byte, int) error { return nil })
		// the message itself was never sent, its outcome is not in doubt.
		if uncertain, ok := errors.AsType[*UncertainOutcomeError](err); ok {
			err = uncertain.Cause
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func NewSubmission(session string, fields SubmissionRequest) (*OperationHandle, error) {
	id := fields.SubmissionID
	if id == "" {
		var err error
		id, err = operationID()
		if err != nil {
			return nil, err
		}
	}
	kind := fields.Type
	if kind == "" || kind == "user" {
		kind = "message"
	}
	var body any
	var pending []upload
	switch kind {
	case "message":
		if fields.Content == nil {
			return nil, errors.New("message input requires text")
		}
		named, uploads, err := messageUploads(fields.Images)
		if err != nil {
			return nil, err
		}
		pending = uploads
		body = protocol.MessageInputRequest{Kind: kind, Text: *fields.Content, Images: named, Pastes: fields.Pastes, ClientID: optionalText(fields.ClientID)}
	case "continue":
		body = protocol.ContinueInputRequest{Kind: kind, ClientID: optionalText(fields.ClientID)}
	case "skill":
		body = protocol.SkillInputRequest{Kind: kind, CandidateID: fields.Name, CatalogRevision: fields.CatalogRevision, Arguments: fields.Arguments, ClientID: optionalText(fields.ClientID)}
	case "command":
		body = protocol.CommandInputRequest{Kind: kind, CommandID: fields.Name, Arguments: fields.CommandArguments, ClientID: optionalText(fields.ClientID)}
	default:
		return nil, fmt.Errorf("unknown input kind %q", kind)
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	handle := &OperationHandle{id: id, kind: kind, sessionID: session, uploads: pending}
	handle.operation = operation{Name: "admit input", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutInputRequestWithBody(base, session, id, &protocol.PutInputParams{}, "application/json", body)
	}, Body: json.RawMessage(payload), Policy: receiptRecovery, Handle: handle}
	return handle, nil
}

func NewCreation(fields CreateSessionRequest) (*OperationHandle, error) {
	kind := fields.Kind
	if kind == "" {
		kind = "new"
	}
	var body any
	switch kind {
	case "new":
		request := protocol.NewSessionRequest{Kind: kind, Workspace: fields.Workspace, Name: optionalText(fields.Name), AssistantName: fields.AssistantName, Prompts: fields.Prompts, ProviderProfile: optionalText(fields.Provider), Model: optionalText(fields.Model), Effort: optionalText(fields.Effort), CyberAccess: optionalText(fields.CyberAccess)}
		if fields.ContextWindow > 0 {
			request.ContextWindow = &fields.ContextWindow
		}
		body = request
	case "fork":
		body = protocol.ForkSessionRequest{Kind: kind, SourceSessionID: fields.SourceSessionID, CheckpointID: fields.CheckpointID, Name: optionalText(fields.Name)}
	case "side_question":
		body = protocol.SideQuestionSessionRequest{Kind: kind, SourceSessionID: fields.SourceSessionID, SideQuestionID: fields.SideQuestionID, Name: optionalText(fields.Name)}
	case "child":
		inputID, err := operationID()
		if err != nil {
			return nil, err
		}
		body = protocol.ChildSessionRequest{Kind: kind, ParentID: fields.ParentID, Address: fields.Address, Name: fields.Name, InitialInputID: inputID, Task: fields.Task, Model: optionalText(fields.Model), Effort: optionalText(fields.Effort)}
	default:
		return nil, fmt.Errorf("unknown creation kind %q", kind)
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	id, err := operationID()
	if err != nil {
		return nil, err
	}
	handle := &OperationHandle{id: id, kind: "creation", sessionID: id}
	handle.operation = operation{Name: "create session", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCreateSessionRequestWithBody(base, id, &protocol.CreateSessionParams{IfNoneMatch: "*"}, "application/json", body)
	}, Body: json.RawMessage(payload), Headers: http.Header{"If-None-Match": {"*"}}, Policy: receiptRecovery, Handle: handle}
	if kind == "side_question" {
		handle.operation.Capability = "side_questions"
	}
	return handle, nil
}

type InputReceipt protocol.Input

func (receipt InputReceipt) Rejection() error {
	if receipt.Admission != "rejected" {
		return nil
	}
	err := &APIError{StatusCode: int(receipt.HTTPStatus)}
	if receipt.Problem != nil {
		err.Code, err.Message = receipt.Problem.Code, receipt.Problem.Detail
		if err.Message == "" {
			err.Message = receipt.Problem.Title
		}
	}
	return err
}

func (receipt InputReceipt) Pending() bool { return value(receipt.Delivery) == "pending" }

func (receipt InputReceipt) Settled() bool {
	return value(receipt.Delivery) == "committed" || value(receipt.Delivery) == "cancelled"
}

func (receipt InputReceipt) InputOrder() int64 { return value(receipt.AcceptanceOrder) }

func (receipt InputReceipt) BlockingDetail() string {
	if receipt.BlockingReason != nil {
		return receipt.BlockingReason.Detail
	}
	return ""
}

func GetInput(ctx context.Context, conn *Connection, session, id string) (InputReceipt, error) {
	var input protocol.Input
	err := executeRead(ctx, conn, operation{Name: "read input", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetInputRequest(base, session, id)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &input); err != nil {
			return err
		}
		if input.ID != id || input.SessionID != session {
			return fieldError("input identity")
		}
		return validInput(input)
	})
	if err != nil {
		return InputReceipt{}, err
	}
	return InputReceipt(input), nil
}

func validInput(input protocol.Input) error {
	if input.ID == "" || input.SessionID == "" {
		return fieldError("input identity")
	}
	switch input.Kind {
	case "message", "continue", "skill", "command", "acp_prompt":
	default:
		return fieldError("input kind")
	}
	switch input.Admission {
	case "accepted":
		return validAcceptedInput(input)
	case "rejected":
		return validRejectedInput(input)
	default:
		return fieldError("input admission")
	}
}

func validAcceptedInput(input protocol.Input) error {
	if input.HTTPStatus != http.StatusAccepted || input.AcceptedAt == nil || input.AcceptanceOrder == nil || *input.AcceptanceOrder < 1 || input.Problem != nil {
		return fieldError("input admission")
	}
	switch value(input.Delivery) {
	case "pending", "committed", "cancelled":
		return nil
	default:
		return fieldError("input admission")
	}
}

func validRejectedInput(input protocol.Input) error {
	valid := input.HTTPStatus >= 400 &&
		input.HTTPStatus <= 599 &&
		input.Problem != nil &&
		input.Delivery == nil &&
		input.AcceptedAt == nil &&
		input.AcceptanceOrder == nil &&
		input.Turn == nil
	if !valid {
		return fieldError("input admission")
	}
	return nil
}

func ResolveOperation(ctx context.Context, conn *Connection, handle *OperationHandle) (InputReceipt, error) {
	return GetInput(ctx, conn, handle.sessionID, handle.id)
}

// A found outcome is authoritative even when it rejects the input. A failed
// lookup leaves admission uncertain and may permit replay of the frozen request.
func executeReceipt[T any](ctx context.Context, conn *Connection, handle *OperationHandle, statuses []int, decode func([]byte, int) (T, error), resolve func(context.Context) (T, bool, error)) (T, error) {
	var result T
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	for attempt := range 2 {
		err := executeMutation(ctx, conn, handle.operation, statuses, func(body []byte, status int) error {
			var decodeErr error
			result, decodeErr = decode(body, status)
			return decodeErr
		})
		if err == nil {
			return result, nil
		}
		if !isRetriableReceiptError(handle, err) {
			return result, err
		}
		if ctx.Err() != nil {
			return result, uncertainOperation(handle.operation, err)
		}
		resolved, found, lookupErr := resolve(ctx)
		if found {
			return resolved, lookupErr
		}
		if IsOperationExpired(lookupErr) {
			return result, uncertainOperation(handle.operation, lookupErr)
		}
		if isAuthoritativeCreationLookupError(handle, lookupErr) {
			return result, lookupErr
		}
		if attempt == 1 {
			return result, uncertainOperation(handle.operation, err)
		}
	}
	panic("unreachable admission retry budget")
}

func isRetriableReceiptError(handle *OperationHandle, err error) bool {
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); uncertain {
		return true
	}
	api, ok := errors.AsType[*APIError](err)
	return ok && handle.kind == "creation" && api.StatusCode == http.StatusPreconditionFailed
}

func isAuthoritativeCreationLookupError(handle *OperationHandle, err error) bool {
	if handle.kind != "creation" {
		return false
	}
	api, ok := errors.AsType[*APIError](err)
	if !ok {
		return false
	}
	if api.Code == "creation_conflict" {
		return true
	}
	return len(api.Decision) > 0 &&
		api.StatusCode >= http.StatusBadRequest &&
		api.StatusCode < http.StatusInternalServerError &&
		api.StatusCode != http.StatusNotFound
}

func ResolveCreation(ctx context.Context, conn *Connection, handle *OperationHandle) (Session, error) {
	submitted, ok := handle.operation.Body.(json.RawMessage)
	if !ok {
		return Session{}, fieldError("creation request")
	}
	session, err := GetSession(ctx, conn, handle.id)
	if err != nil {
		if api, ok := errors.AsType[*APIError](err); ok && len(api.Decision) > 0 {
			var decision protocol.CreationDecision
			if parseErr := decodeRequired(api.Decision, &decision); parseErr != nil {
				return Session{}, &ProtocolError{Code: "invalid_response", Operation: "read creation decision", Cause: parseErr}
			}
			if decision.Kind != "creation" || decision.SessionID != handle.ID() {
				return Session{}, fieldError("creation decision identity")
			}
			if decision.Creation != nil && !sameCreationIntent(submitted, decision.Creation.Submitted) {
				return Session{}, &APIError{StatusCode: http.StatusConflict, Code: "creation_conflict", Message: "the session ID belongs to another creation intent"}
			}
		}
		return Session{}, err
	}
	if session.wire.Creation == nil {
		return Session{}, fieldError("creation")
	}
	if !sameCreationIntent(submitted, session.wire.Creation.Submitted) {
		return Session{}, &APIError{StatusCode: http.StatusConflict, Code: "creation_conflict", Message: "the session ID belongs to another creation intent"}
	}

	return session, nil
}

func IsOperationExpired(err error) bool {
	api, ok := errors.AsType[*APIError](err)
	return ok && (api.StatusCode == http.StatusGone || api.Code == "identity_expired")
}

func sameCreationIntent(expected, stored json.RawMessage) bool {
	var left, right map[string]any
	if json.Unmarshal(expected, &left) != nil || json.Unmarshal(stored, &right) != nil {
		return false
	}
	var optional []string
	switch left["kind"] {
	case "new":
		optional = []string{"name", "provider_profile", "model", "effort"}
	case "fork":
		optional = []string{"name"}
	case "side_question":
		optional = []string{"name"}
	case "child":
		optional = []string{"model", "effort"}
	}
	for _, key := range optional {
		if _, ok := left[key]; !ok {
			left[key] = nil
		}
	}
	// Only new-session intent has daemon-normalized Standard mode.
	if left["kind"] == "new" {
		if left["cyber_access"] == nil {
			delete(left, "cyber_access")
		}
		if right["cyber_access"] == nil {
			delete(right, "cyber_access")
		}
	}
	return reflect.DeepEqual(left, right)
}
