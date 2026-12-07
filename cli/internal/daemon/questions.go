package daemon

import (
	"context"
	"encoding/json"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

// questionsVia is how this client names itself when it settles a set, so the
// answer says where it was given.
var questionsVia = "terminal"

type QuestionOption struct {
	Label       string
	Description string
}

type QuestionItem struct {
	ID          string
	Label       string
	Question    string
	Options     []QuestionOption
	Multi       bool
	Recommended []int
	Placeholder string
}

type QuestionSet struct {
	ID              string
	SessionID       string
	AskerName       string
	TargetSessionID *string
	TargetName      string
	Title           string
	Blocking        bool
	Status          string
	Questions       []QuestionItem
	Reason          string
	Revision        int64
	CreatedAt       int64
	UpdatedAt       int64
	SettledAt       *int64
}

func questionSetValue(raw protocol.QuestionSet) QuestionSet {
	qs := make([]QuestionItem, 0, len(raw.Questions))
	for _, item := range raw.Questions {
		opts := make([]QuestionOption, 0, len(item.Options))
		for _, opt := range item.Options {
			opts = append(opts, QuestionOption{
				Label:       opt.Label,
				Description: opt.Description,
			})
		}
		recs := make([]int, 0, len(item.Recommended))
		for _, idx := range item.Recommended {
			recs = append(recs, int(idx))
		}
		qs = append(qs, QuestionItem{
			ID:          item.ID,
			Label:       item.Label,
			Question:    item.Question,
			Options:     opts,
			Multi:       item.Multi,
			Recommended: recs,
			Placeholder: item.Placeholder,
		})
	}
	return QuestionSet{
		ID:              raw.ID,
		SessionID:       raw.SessionID,
		AskerName:       raw.AskerName,
		TargetSessionID: raw.TargetSessionID,
		TargetName:      raw.TargetName,
		Title:           raw.Title,
		Blocking:        raw.Blocking,
		Status:          raw.Status,
		Questions:       qs,
		Reason:          raw.Reason,
		Revision:        raw.Revision,
		CreatedAt:       raw.CreatedAt,
		UpdatedAt:       raw.UpdatedAt,
		SettledAt:       raw.SettledAt,
	}
}

// ListQuestions reads open user-facing question sets for this session.
func (c *ChatClient) ListQuestions(ctx context.Context) ([]QuestionSet, error) {
	if c == nil || c.conn == nil {
		return nil, nil
	}
	var payload protocol.QuestionSetList
	status := "open"
	err := executeRead(ctx, c.conn, operation{
		Name: "list session questions",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewListSessionQuestionsRequest(base, c.agentID, &protocol.ListSessionQuestionsParams{Status: &status})
		},
		Policy: readRecovery,
	}, func(data []byte) error {
		return json.Unmarshal(data, &payload)
	})
	if err != nil {
		return nil, err
	}
	sets := make([]QuestionSet, 0, len(payload.Sets))
	for _, raw := range payload.Sets {
		sets = append(sets, questionSetValue(raw))
	}
	return sets, nil
}

// AnswerQuestions submits answers to an open user-facing question set.
func (c *ChatClient) AnswerQuestions(ctx context.Context, setID string, revision int64, answers map[string]any) (QuestionSet, error) {
	var raw protocol.QuestionSet
	body := protocol.QuestionAnswerRequest{
		Answers:  answers,
		Revision: &revision,
		Via:      &questionsVia,
	}
	err := executeMutation(ctx, c.conn, operation{
		Name: "answer question set",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewAnswerQuestionSetRequest(base, setID, body)
		},
		Policy: noRecovery,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}

// DismissQuestions dismisses an open user-facing question set without answering.
func (c *ChatClient) DismissQuestions(ctx context.Context, setID string, revision int64, reason string) (QuestionSet, error) {
	var raw protocol.QuestionSet
	body := protocol.QuestionDismissRequest{
		Revision: &revision,
		Via:      &questionsVia,
	}
	if reason != "" {
		body.Reason = &reason
	}
	err := executeMutation(ctx, c.conn, operation{
		Name: "dismiss question set",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewDismissQuestionSetRequest(base, setID, body)
		},
		Policy: noRecovery,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return json.Unmarshal(data, &raw)
	})
	if err != nil {
		return QuestionSet{}, err
	}
	return questionSetValue(raw), nil
}
