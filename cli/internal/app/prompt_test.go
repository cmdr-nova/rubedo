package app

// Controlled streams verify turn membership, retries, and cleanup after cancellation.
import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

func promptTestConnection(server *httptest.Server) *daemon.Connection {
	return daemon.NewConnection(daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil)
}

func TestPromptPersonaCannotSwitchAnExistingSession(t *testing.T) {
	_, err := (&Service{}).RunPrompt(t.Context(), PromptOptions{SessionID: "existing", Persona: "reviewer"})
	if err == nil || !strings.Contains(err.Error(), "only when creating a new session") {
		t.Fatalf("persona switching was not rejected: %v", err)
	}
}

func TestPromptRequiresDurableInputCapabilityBeforeCreatingASession(t *testing.T) {
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/server" {
			t.Errorf("unsupported prompt issued %s", r.URL)
		}
		var resource map[string]any
		_ = json.Unmarshal([]byte(testwire.Server), &resource)
		resource["capabilities"] = map[string]any{}
		_ = json.NewEncoder(w).Encode(resource)
	}))
	defer server.Close()
	service := Service{Connect: func(ctx context.Context) (*daemon.Connection, error) {
		return daemon.Attach(ctx, daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	}}
	_, err := service.RunPrompt(t.Context(), PromptOptions{Prompt: "hello"})
	if _, ok := errors.AsType[*daemon.CompatibilityError](err); !ok {
		t.Fatalf("missing capability dispatched a submission: %v", err)
	}
}

func promptEntry(id, text, run string, position int64) map[string]any {
	return map[string]any{"id": id, "position": position, "kind": "assistant", "created_at": nil, "input_id": nil, "turn_id": run, "checkpoint_id": nil, "phase": "final", "content_complete": true, "content": []any{map[string]any{"kind": "text", "text": text}}, "tool": nil}
}

func TestPromptFollowsCombinedSubmissionThroughRetryAndCompletion(t *testing.T) {
	submitted := make(chan string, 1)
	server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/sessions/test/inputs/"):
			id := strings.TrimPrefix(r.URL.Path, "/sessions/test/inputs/")
			submitted <- id
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(testwire.Input("test", id, "message", "pending"))
		case r.Method == http.MethodGet && r.URL.Path == "/sessions/test/history":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"items":      []any{promptEntry("m1", "before retry", "combined", 1), promptEntry("m2", "combined final answer", "combined", 2)},
				"older":      nil,
				"newer":      nil,
				"high_water": 2,
			})
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	}), func(ctx context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 0, "snapshot": testwire.Session("test", testwire.GenerationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
		var id string
		select {
		case id = <-submitted:
		case <-ctx.Done():
			return
		}
		input := testwire.Input("test", id, "message", "committed")
		input["turn"] = map[string]any{"id": "combined", "state": "running", "started_at": "2026-10-03T00:00:00Z", "ended_at": nil, "outcome": nil}
		events := []any{
			testwire.Event("input", 1, map[string]any{"input": input}),
			testwire.Event("message", 2, map[string]any{"entry_id": "m1", "position": 1, "kind": "assistant", "replaces_live_ids": []string{}}),
			testwire.Event("error", 3, map[string]any{"run_id": "combined", "code": "temporary", "message": "temporary failure"}),
			testwire.Event("retry", 4, map[string]any{"run_id": "combined", "attempt": 2, "reason": map[string]any{"code": "retry", "detail": "retrying"}, "delay_ms": 0}),
			testwire.Event("message", 5, map[string]any{"entry_id": "m2", "position": 2, "kind": "assistant", "replaces_live_ids": []string{}}),
			testwire.Event("turn_completed", 6, map[string]any{"run_id": "combined", "state": "completed", "input_ids": []string{id, "other"}, "input_count": 2, "truncated": false}),
		}
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 6, "events": events})
		<-ctx.Done()
	})
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	answer, err := awaitReply(ctx, daemon.NewChatClient(promptTestConnection(server), "test"), "hello")
	if err != nil || answer != "combined final answer" {
		t.Fatalf("combined reply: %q %v", answer, err)
	}
}

func TestPromptStopsWhenWaitingInputsAreBlocked(t *testing.T) {
	submitted, cancelled := make(chan string, 1), make(chan struct{})
	server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/sessions/test/inputs/"):
			id := strings.TrimPrefix(r.URL.Path, "/sessions/test/inputs/")
			submitted <- id
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(testwire.Input("test", id, "message", "pending"))
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/cancel"):
			id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/sessions/test/inputs/"), "/cancel")
			_ = json.NewEncoder(w).Encode(map[string]any{"input": testwire.Input("test", id, "message", "committed"), "result": "cancelled"})
			close(cancelled)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	}), func(ctx context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 0, "snapshot": testwire.Session("test", testwire.GenerationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
		select {
		case <-submitted:
		case <-ctx.Done():
			return
		}
		blocked := testwire.Event("error", 1, map[string]any{"run_id": nil, "code": "session_error", "message": "waiting inputs are blocked: Claude is not authenticated"})
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 1, "events": []any{blocked}})
		<-ctx.Done()
	})
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	_, err := awaitReply(ctx, daemon.NewChatClient(promptTestConnection(server), "test"), "hello")
	if err == nil || !strings.Contains(err.Error(), "Claude is not authenticated") || !strings.Contains(err.Error(), "queued submission cancelled") {
		t.Fatalf("blocked input: %v", err)
	}
	<-cancelled
}

func TestPromptCancellationReportsSharedWorkAndCleanupFailure(t *testing.T) {
	for _, fixture := range []struct {
		name, outcome, want string
		status              int
	}{{"shared", "shared_running", "shared turn is still running", 200}, {"cleanup failure", "", "cancellation unconfirmed", 503}} {
		t.Run(fixture.name, func(t *testing.T) {
			submitted, cancelled := make(chan struct{}), make(chan struct{})
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch {
				case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/sessions/test/inputs/"):
					id := strings.TrimPrefix(r.URL.Path, "/sessions/test/inputs/")
					w.WriteHeader(http.StatusAccepted)
					_ = json.NewEncoder(w).Encode(testwire.Input("test", id, "message", "pending"))
					close(submitted)
				case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/cancel"):
					if r.Context().Err() != nil {
						t.Error("cleanup reused cancelled context")
					}
					id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/sessions/test/inputs/"), "/cancel")
					if fixture.status != http.StatusOK {
						testwire.WriteProblem(w, fixture.status, "daemon_unavailable", "cleanup failed")
					} else {
						_ = json.NewEncoder(w).Encode(map[string]any{"input": testwire.Input("test", id, "message", "committed"), "result": fixture.outcome})
					}
					close(cancelled)
				default:
					t.Errorf("unexpected operation %s %s", r.Method, r.URL)
					w.WriteHeader(http.StatusNotFound)
				}
			}), func(ctx context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
				stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 0, "snapshot": testwire.Session("test", testwire.GenerationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
				<-ctx.Done()
			})
			defer server.Close()
			go func() { <-submitted; cancel() }()
			_, err := awaitReply(ctx, daemon.NewChatClient(promptTestConnection(server), "test"), "hello")
			if err == nil || !strings.Contains(err.Error(), fixture.want) {
				t.Fatalf("cancellation report %v", err)
			}
			select {
			case <-cancelled:
			default:
				t.Error("cleanup not attempted")
			}
		})
	}
}

func TestEphemeralRejectsExistingSession(t *testing.T) {
	_, err := (&Service{}).RunPrompt(t.Context(), PromptOptions{SessionID: "existing", Ephemeral: true})
	if err == nil || !strings.Contains(err.Error(), "only when creating a new session") {
		t.Fatalf("existing-session cleanup was not rejected: %v", err)
	}
}

func TestEphemeralCleanupUsesExactLeafEvenAfterCancellation(t *testing.T) {
	const id = "019c1234-5678-7000-8000-0000000000ab"
	configuration := testwire.Configuration(id)
	deleted := make(chan string, 1)
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/sessions/"+id+"/configuration":
			w.Header().Set("ETag", configuration["etag"].(string))
			_ = json.NewEncoder(w).Encode(configuration["value"])
		case r.Method == http.MethodDelete && r.URL.Path == "/sessions/"+id:
			if r.URL.Query().Get("scope") != "leaf" || r.Header.Get("If-Match") != configuration["etag"] {
				t.Errorf("unconditional or non-leaf deletion: %s", r.URL)
			}
			deleted <- r.URL.Path
			_ = json.NewEncoder(w).Encode(map[string]any{"deleted_count": 1, "deleted_ids": []string{id}, "remaining_count": 0, "remaining": []any{}, "state": "complete", "truncated": false})
		default:
			t.Errorf("unexpected request: %s %s", r.Method, r.URL)
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		}
	}))
	defer server.Close()
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := cleanupPromptSession(ctx, promptTestConnection(server), id); err != nil {
		t.Fatal(err)
	}
	select {
	case <-deleted:
	default:
		t.Fatal("session was not deleted")
	}
}
