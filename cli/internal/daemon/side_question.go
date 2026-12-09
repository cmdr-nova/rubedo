package daemon

import (
	"context"
	"io"
	"net/http"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"
)

// SideQuestion uses the generated OpenAPI contract type.
type SideQuestion = protocol.SideQuestion

const (
	maxSideQuestionBytes = 16384
	maxSideAnswerBytes   = 65536
)

func NewSideQuestionID() (string, error) { return operationID() }

func validSideQuestion(question SideQuestion) error {
	if err := validSideQuestionHeader(question); err != nil {
		return err
	}
	if question.ContinuationSessionID != nil && (*question.ContinuationSessionID == "" || question.Status != "answered") {
		return fieldError("side question continuation")
	}
	return validSideQuestionStatus(question)
}

func validSideQuestionHeader(question SideQuestion) error {
	invalid := question.ID == "" ||
		question.Question == "" ||
		len(question.Question) > maxSideQuestionBytes ||
		!utf8.ValidString(question.Question) ||
		strings.ContainsRune(question.Question, 0) ||
		question.AskedAt < 0
	if invalid {
		return fieldError("side question")
	}
	return nil
}

func validSideQuestionStatus(question SideQuestion) error {
	switch question.Status {
	case "running", "cancelled":
		if question.Answer != nil || question.Error != nil {
			return fieldError("side question status")
		}
		return nil
	case "answered":
		if !validAnsweredSideQuestion(question) {
			return fieldError("side question status")
		}
		return nil
	case "failed":
		if question.Answer != nil || question.Error == nil || *question.Error == "" {
			return fieldError("side question status")
		}
		return nil
	default:
		return fieldError("side question status")
	}
}

func validAnsweredSideQuestion(question SideQuestion) bool {
	return question.Answer != nil &&
		question.Error == nil &&
		utf8.ValidString(*question.Answer) &&
		len(*question.Answer) <= maxSideAnswerBytes
}

func decodeSideQuestion(data []byte) (SideQuestion, error) {
	var envelope protocol.SideQuestionEnvelope
	if err := decodeRequired(data, &envelope, "side_question"); err != nil {
		return SideQuestion{}, err
	}
	return envelope.SideQuestion, validSideQuestion(envelope.SideQuestion)
}

// AskSideQuestion uses the stable client UUIDv7 supplied by the caller. The
// same ID and question may safely be replayed after an uncertain failure.
func AskSideQuestion(ctx context.Context, conn *Connection, session, id, question string) (SideQuestion, error) {
	var result SideQuestion
	err := executeMutation(ctx, conn, operation{Capability: "side_questions", Name: "ask side question", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutSideQuestionRequestWithBody(base, session, id, "application/json", body)
	}, Body: protocol.SideQuestionRequest{Question: question}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeSideQuestion(data)
		if err == nil && (result.ID != id || result.Question != question) {
			return fieldError("side question identity")
		}
		return err
	})
	return result, err
}

func CancelSideQuestion(ctx context.Context, conn *Connection, session, id string) (SideQuestion, error) {
	var result SideQuestion
	err := executeMutation(ctx, conn, operation{Capability: "side_questions", Name: "cancel side question", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewCancelSideQuestionRequestWithBody(base, session, id, "application/json", body)
	}, Body: protocol.EmptyRequest{}, Policy: noRecovery}, []int{200}, func(data []byte, _ int) error {
		var err error
		result, err = decodeSideQuestion(data)
		if err == nil && result.ID != id {
			return fieldError("side question identity")
		}
		return err
	})
	return result, err
}

func (c *ChatClient) AskSideQuestion(ctx context.Context, id, question string) (SideQuestion, error) {
	return AskSideQuestion(ctx, c.conn, c.agentID, id, question)
}

func (c *ChatClient) CancelSideQuestion(ctx context.Context, id string) (SideQuestion, error) {
	return CancelSideQuestion(ctx, c.conn, c.agentID, id)
}

// SideQuestionsSupported reports whether the attached daemon advertises the
// side_questions capability. An unattached connection reports false.
func (c *ChatClient) SideQuestionsSupported() bool {
	return c.conn != nil && c.conn.capability("side_questions") >= 2
}

// ContinueSideQuestion creates the continuation session frozen in handle.
func (c *ChatClient) ContinueSideQuestion(ctx context.Context, handle *OperationHandle) (Session, error) {
	return CreateSessionOperation(ctx, c.conn, handle)
}

// OpenSideQuestionContinuation reads the session a finished Continue created.
func (c *ChatClient) OpenSideQuestionContinuation(ctx context.Context, id string) (Session, error) {
	return GetSession(ctx, c.conn, id)
}
