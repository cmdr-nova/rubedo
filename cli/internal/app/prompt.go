package app

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
)

type PromptOptions struct {
	CyberAccess                                  *string
	Prompt, SessionID, Workspace, Model, Persona string
	Timeout                                      time.Duration
	ContextWindow                                int64 // tokens the session compacts against; zero keeps its window
}
type PromptResult struct{ SessionID, Answer string }

// RunPrompt waits for the reply to this invocation's turn. Zero timeout is unlimited.
func (s *Service) RunPrompt(ctx context.Context, options PromptOptions) (PromptResult, error) {
	prompt, sessionID, cwd, model, timeout := options.Prompt, options.SessionID, options.Workspace, options.Model, options.Timeout
	if sessionID != "" && options.Persona != "" {
		return PromptResult{}, errors.New("--persona applies only when creating a new session")
	}
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	conn, err := s.Connect(ctx)
	if err != nil {
		return PromptResult{}, err
	}
	var choice modelChoice
	if model != "" {
		profiles, profileErr := daemon.ProviderProfiles(ctx, conn)
		if profileErr != nil {
			return PromptResult{}, profileErr
		}
		if choice, err = chooseModel(configuredModels(ctx, conn, profiles), profiles.Active, model); err != nil {
			return PromptResult{}, err
		}
	}
	if sessionID != "" {
		if sessionID, err = resolveSession(ctx, conn, sessionID); err != nil {
			return PromptResult{}, err
		}
	}
	if sessionID == "" {
		create := daemon.CreateSessionRequest{Workspace: cwd, ContextWindow: options.ContextWindow, CyberAccess: accessValue(options.CyberAccess)}
		if options.Persona != "" {
			definition, _, personaErr := daemon.GetPersona(ctx, conn, cwd, options.Persona)
			if personaErr != nil {
				return PromptResult{}, personaErr
			}
			prompts := daemon.PersonaPrompts(definition)
			create.Prompts = &prompts
			create.AssistantName = &definition.Name
			if defaultsErr := daemon.ApplyPersonaDefaults(definition, &create, model != ""); defaultsErr != nil {
				return PromptResult{}, defaultsErr
			}
		}
		if model != "" {
			create.Provider, create.Model = choice.provider, choice.model
		}
		session, createErr := daemon.CreateSession(ctx, conn, create)
		if createErr != nil {
			return PromptResult{}, createErr
		}
		sessionID = session.ID
	} else {
		if model != "" || options.CyberAccess != nil {
			if switchErr := switchModelAccess(ctx, conn, sessionID, choice, "", options.CyberAccess); switchErr != nil {
				return PromptResult{}, switchErr
			}
		}
		if options.ContextWindow > 0 {
			if _, windowErr := daemon.SetContextWindow(ctx, conn, sessionID, "", &options.ContextWindow); windowErr != nil {
				return PromptResult{}, windowErr
			}
		}
	}

	client := daemon.NewChatClient(conn, sessionID)
	answer, err := awaitReply(ctx, client, prompt)
	if err == nil {
		return PromptResult{SessionID: sessionID, Answer: answer}, nil
	}
	switch {
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		return PromptResult{}, fmt.Errorf("timed out after %s; %w; the session is %s", timeout, err, sessionID)
	case ctx.Err() != nil:
		return PromptResult{}, fmt.Errorf("interrupted; %w; the session is %s", err, sessionID)
	}
	if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](err); uncertain {
		return PromptResult{}, fmt.Errorf("%w; the session is %s", err, sessionID)
	}
	return PromptResult{}, err
}

// awaitReply follows the logical turn containing this submission. The actor
// publishes membership before any worker events, and completion after them.
func awaitReply(ctx context.Context, client *daemon.ChatClient, prompt string) (answer string, failure error) {
	handle, err := client.PrepareTurn(prompt, nil, nil, false)
	if err != nil {
		return "", err
	}
	submissionID := handle.ID()
	defer func() {
		if failure != nil && ctx.Err() != nil {
			if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](failure); !uncertain {
				uncertain := &daemon.UncertainOutcomeError{Operation: "await turn", Handle: handle, Cause: failure}
				failure = fmt.Errorf("%w; %w", uncertain, failure)
			}
		}
	}()
	streamCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	submitted := false
	defer func() {
		if failure == nil || !submitted {
			return
		}
		failure = cancelSubmittedTurn(ctx, client, submissionID, failure)
	}()
	ready, events, streamDone := startReplyStream(streamCtx, client)
	select {
	case <-ready:
	case err := <-streamDone:
		return "", fmt.Errorf("could not follow the session: %w", err)
	case <-ctx.Done():
		return "", ctx.Err()
	}
	// A failed request can already have reached the actor. Cleanup always uses
	// its identity, so it cannot interrupt a different client's turn.
	submitted = true
	if _, err := client.SubmitOperation(ctx, handle); err != nil {
		return "", err
	}
	// Discard the initial reset already acknowledged before submission.
	tracker := replyTracker{submissionID: submissionID, initialReset: true}
	for {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case err := <-streamDone:
			return "", &daemon.UncertainOutcomeError{Operation: "await turn", Handle: handle, Cause: fmt.Errorf("lost the session stream before the turn finished: %w", err)}
		case event := <-events:
			done, text, err := tracker.apply(event, handle)
			if done {
				return text, err
			}
		}
	}
}

func cancelSubmittedTurn(ctx context.Context, client *daemon.ChatClient, submissionID string, failure error) error {
	cleanupCtx, stop := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer stop()
	outcome, err := client.CancelSubmission(cleanupCtx, submissionID)
	if err != nil {
		return fmt.Errorf("%w; cancellation unconfirmed: %w", failure, err)
	}
	switch outcome {
	case "cancelled_queued":
		return fmt.Errorf("%w; queued submission cancelled", failure)
	case "interrupt_requested":
		return fmt.Errorf("%w; interruption requested for the turn", failure)
	case "shared_running":
		return fmt.Errorf("%w; the shared turn is still running", failure)
	case "not_pending":
		return fmt.Errorf("%w; submission is no longer pending", failure)
	}
	return failure
}

func startReplyStream(ctx context.Context, client *daemon.ChatClient) (<-chan struct{}, <-chan daemon.StreamEvent, <-chan error) {
	ready := make(chan struct{})
	events := make(chan daemon.StreamEvent, 64)
	streamDone := make(chan error, 1)
	go func() {
		streamDone <- client.Stream(ctx, 0, func(event daemon.StreamEvent) error {
			if event.Type == daemon.EventReset {
				select {
				case <-ready:
				default:
					close(ready)
				}
			}
			if event.Replayed {
				return nil
			}
			select {
			case events <- event:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
	}()
	return ready, events, streamDone
}

type replyTracker struct {
	submissionID string
	turnID       string
	answer       string
	failure      error
	initialReset bool
}

func (r *replyTracker) apply(event daemon.StreamEvent, handle *daemon.OperationHandle) (bool, string, error) {
	if event.Type == daemon.EventReset && r.initialReset {
		r.initialReset = false
		return false, "", nil
	}
	if event.Type == daemon.EventReset {
		return true, "", &daemon.UncertainOutcomeError{Operation: "await turn", Handle: handle, Cause: errors.New("session stream reset before the submission completed")}
	}
	if event.Type == daemon.EventTurnMembership && slices.Contains(event.SubmissionIDs, r.submissionID) {
		r.turnID = event.TurnID
	}
	// Waiting inputs the daemon cannot start (no credentials, a broken
	// provider) are retried every 15 s with an error outside any turn;
	// nobody is there to fix it, so the prompt stops instead.
	if r.turnID == "" && event.Type == daemon.EventError && event.TurnID == "" {
		return true, "", errors.New(event.Text)
	}
	if r.turnID == "" || event.TurnID != "" && event.TurnID != r.turnID {
		return false, "", nil
	}
	switch event.Type {
	case daemon.EventMessage:
		r.answer, r.failure = event.Text, nil
	case daemon.EventError:
		r.failure = errors.New(event.Text)
	case daemon.EventInterrupted:
		r.failure = errors.New("the turn was interrupted")
	case daemon.EventRetry:
		r.failure = nil
	case daemon.EventTurnCompleted:
		if event.TurnID != r.turnID {
			return false, "", nil
		}
		if event.Outcome == daemon.OutcomeInterrupted {
			return true, "", errors.New("the turn was interrupted")
		}
		if event.Outcome == daemon.OutcomeFailed && r.failure == nil {
			r.failure = errors.New("the turn failed")
		}
		if r.failure != nil {
			return true, "", r.failure
		}
		if r.answer == "" {
			return true, "", errors.New("the turn ended without an assistant reply")
		}
		return true, r.answer, nil
	case daemon.EventReset, daemon.EventText, daemon.EventUser, daemon.EventTurnMembership,
		daemon.EventThinking, daemon.EventNote, daemon.EventCompacted, daemon.EventToolProgress,
		daemon.EventTool, daemon.EventUsage, daemon.EventKernel, daemon.EventGlances,
		daemon.EventInvalidate, daemon.EventCommitted, daemon.EventShellCommand, daemon.EventSideQuestion:
	}
	return false, "", nil
}
