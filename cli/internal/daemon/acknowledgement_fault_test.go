// Lost or corrupted acknowledgements of receipt-backed mutations: a session
// creation, a turn submission, and a sign-in start. The fake daemon is checked
// against docs/openapi.yaml; the fault layer outside it corrupts only the first
// admission response, after the fake has recorded the effect, so each case
// tests loss that follows execution.
package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

const (
	ackDrop        = "drop"
	ackHideReceipt = "drop and hide the receipt once"
	ackTruncate    = "truncate"
	ackUnavailable = "unavailable"
	ackEmpty       = "empty"
	ackMalformed   = "malformed"
	ackMissing     = "missing fields"
	ackNegative    = "negative"
	ackWrongStatus = "wrong status"
	ackCancel      = "cancel"
	ackExpired     = "drop and expire the receipt"
	ackRejected    = "rejected"
)

// ackFakeDaemon keeps each admitted resource by ID, answers a repeated
// admission the way the daemon does, and records every request it reaches.
type ackFakeDaemon struct {
	mu    sync.Mutex
	fault string
	// standardOnly stores every creation as Standard, the way another
	// intent that won the same session ID would be stored.
	standardOnly bool
	admitted     chan struct{}
	faulted      bool
	hidden       bool
	effects      map[string]json.RawMessage
	rejected     map[string]bool
	requests     []string
	admission    []string
}

func (fake *ackFakeDaemon) reset(fault string) {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	fake.fault, fake.faulted, fake.hidden = fault, false, false
	fake.requests, fake.admission = nil, nil
	fake.admitted = make(chan struct{}, 1)
}

func (fake *ackFakeDaemon) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if r.Method == http.MethodPut {
		fake.admission = append(fake.admission, r.URL.Path+" "+string(body))
	}
	segments := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	switch {
	case len(segments) == 2 && segments[0] == "sessions":
		fake.session(w, r, segments[1], body)
	case len(segments) == 4 && segments[2] == "inputs":
		fake.input(w, r, segments[1], segments[3])
	case len(segments) == 3 && segments[1] == "logins":
		fake.login(w, r, segments[2], body)
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
	}
}

func writeJSON(w http.ResponseWriter, v any) {
	encoded, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	_, _ = w.Write(append(encoded, '\n'))
}

func (fake *ackFakeDaemon) session(w http.ResponseWriter, r *http.Request, id string, body []byte) {
	decision := func(status int) map[string]any {
		return map[string]any{
			"type": "about:blank", "title": "Rejected", "status": status, "code": "unknown_provider", "detail": "unknown provider",
			"decision": map[string]any{"kind": "creation", "session_id": id, "admission": "rejected", "http_status": status, "creation": nil, "decided_at": "2026-10-03T00:00:00Z", "deleted_at": nil},
		}
	}
	if fake.rejected[id] {
		w.Header().Set("Content-Type", "application/problem+json")
		w.WriteHeader(http.StatusBadRequest)
		writeJSON(w, decision(http.StatusBadRequest))
		return
	}
	stored, exists := fake.effects[id]
	if r.Method == http.MethodPut {
		if exists {
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "the session exists")
			return
		}
		if fake.fault == ackRejected {
			fake.rejected[id] = true
			w.Header().Set("Content-Type", "application/problem+json")
			w.WriteHeader(http.StatusBadRequest)
			writeJSON(w, decision(http.StatusBadRequest))
			return
		}
		var submitted map[string]any
		_ = json.Unmarshal(body, &submitted)
		if fake.standardOnly {
			delete(submitted, "cyber_access")
		}
		for _, key := range []string{"name", "provider_profile", "model", "effort"} {
			if _, present := submitted[key]; !present {
				submitted[key] = nil
			}
		}
		var err error
		stored, err = json.Marshal(submitted)
		if err != nil {
			panic(err)
		}
		fake.effects[id] = stored
		w.WriteHeader(http.StatusCreated)
	} else if !exists {
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such session")
		return
	}
	session := testwire.Session(id, testwire.GenerationA, 0)
	session["creation"] = map[string]any{"submitted": stored, "resolved": map[string]any{"workspace": "/work", "provider_profile": nil, "model": nil, "effort": nil}}
	w.Header().Set("ETag", `"revision-a"`)
	writeJSON(w, session)
}

func (fake *ackFakeDaemon) input(w http.ResponseWriter, r *http.Request, session, id string) {
	key := session + "/" + id
	if _, exists := fake.effects[key]; !exists {
		if r.Method != http.MethodPut {
			testwire.WriteProblem(w, http.StatusNotFound, "input_unknown", "no such input")
			return
		}
		fake.effects[key] = json.RawMessage(`{}`)
	}
	if r.Method == http.MethodPut {
		w.WriteHeader(http.StatusAccepted)
	}
	writeJSON(w, testwire.Input(session, id, "message", "pending"))
}

func (fake *ackFakeDaemon) login(w http.ResponseWriter, r *http.Request, id string, body []byte) {
	if _, exists := fake.effects[id]; !exists {
		if r.Method != http.MethodPut {
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such login")
			return
		}
		fake.effects[id] = body
		w.Header().Set("ETag", `"login-a"`)
		w.WriteHeader(http.StatusCreated)
	} else {
		w.Header().Set("ETag", `"login-a"`)
	}
	var request struct {
		Provider string `json:"provider"`
	}
	_ = json.Unmarshal(fake.effects[id], &request)
	writeJSON(w, map[string]any{"id": id, "provider": request.Provider, "url": "https://provider.example/authorize", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
}

// faults corrupts the first admission acknowledgement after the checked fake
// has answered it, and hides or expires the receipt lookup when asked.
func (fake *ackFakeDaemon) faults(checked http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fake.mu.Lock()
		fault := fake.fault
		lookup := r.Method == http.MethodGet && r.URL.Path != "/server"
		hide := lookup && fault == ackHideReceipt && fake.faulted && !fake.hidden
		expire := lookup && fault == ackExpired && fake.faulted
		first := r.Method == http.MethodPut && !fake.faulted
		if r.URL.Path != "/server" {
			fake.requests = append(fake.requests, r.Method+" "+r.URL.Path)
		}
		if hide {
			fake.hidden = true
		}
		if first {
			fake.faulted = true
		}
		admitted := fake.admitted
		fake.mu.Unlock()
		switch {
		case hide:
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown")
			return
		case expire:
			testwire.WriteProblem(w, http.StatusGone, "creation_expired", "expired")
			return
		case !first || fault == "" || fault == ackRejected:
			checked.ServeHTTP(w, r)
			return
		}
		recorded := httptest.NewRecorder()
		checked.ServeHTTP(recorded, r)
		admitted <- struct{}{}
		body, status := recorded.Body.Bytes(), recorded.Code
		switch fault {
		case ackDrop, ackHideReceipt, ackExpired:
			if socket, _, err := w.(http.Hijacker).Hijack(); err == nil {
				_ = socket.Close()
			}
		case ackTruncate:
			w.Header().Set("Content-Length", strconv.Itoa(len(body)+1))
			w.WriteHeader(status)
			_, _ = w.Write(body[:len(body)/2])
		case ackUnavailable:
			http.Error(w, "acknowledgement unavailable", http.StatusServiceUnavailable)
		case ackEmpty:
			w.WriteHeader(status)
		case ackMalformed:
			w.WriteHeader(status)
			_, _ = w.Write([]byte("{"))
		case ackMissing:
			w.WriteHeader(status)
			_, _ = w.Write([]byte("{}"))
		case ackNegative:
			w.WriteHeader(status)
			_, _ = w.Write([]byte(`{"admission":"accepted","http_status":false}`))
		case ackWrongStatus:
			if status == http.StatusCreated {
				status = http.StatusAccepted
			} else {
				status = http.StatusCreated
			}
			w.WriteHeader(status)
			_, _ = w.Write(body)
		case ackCancel:
			<-r.Context().Done()
		}
	})
}

func newAckFakeDaemon(t *testing.T) (*ackFakeDaemon, *Connection) {
	t.Helper()
	checker, err := testwire.NewChecker()
	if err != nil {
		t.Fatal(err)
	}
	fake := &ackFakeDaemon{effects: map[string]json.RawMessage{}, rejected: map[string]bool{}, admitted: make(chan struct{}, 1)}
	server := httptest.NewServer(fake.faults(checker.Handler(serverResource(fake.serve))))
	t.Cleanup(func() {
		for _, failure := range checker.Failures() {
			t.Errorf("OpenAPI: %v", failure)
		}
	})
	t.Cleanup(server.Close)
	return fake, attachFake(t, server)
}

// Whatever happens to the first acknowledgement, the operation resolves to
// the one admitted resource. Every admission it sends names the same resource
// with the same frozen body, it sends at most two, and a receipt the daemon
// cannot find yet replays the original intent once rather than inventing one.
func TestLostAcknowledgementResolvesTheOneAdmittedEffect(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	kinds := []string{"creation", "submission", "sign-in"}
	faults := []string{ackDrop, ackHideReceipt, ackTruncate, ackUnavailable, ackEmpty, ackMalformed, ackMissing, ackNegative, ackWrongStatus}
	property.Check(t, func(r *rapid.T) {
		kind := rapid.SampledFrom(kinds).Draw(r, "kind")
		fault := rapid.SampledFrom(faults).Draw(r, "fault")
		fake.reset(fault)
		var identity string
		var err error
		switch kind {
		case "creation":
			var handle *OperationHandle
			handle, err = NewCreation(CreateSessionRequest{Workspace: "/work"})
			if err != nil {
				r.Fatal(err)
			}
			identity = handle.ID()
			var created Session
			created, err = CreateSessionOperation(context.Background(), conn, handle)
			if err == nil && created.ID != identity {
				r.Fatalf("recovered session %s, admitted %s", created.ID, identity)
			}
		case "submission":
			text := "exactly one uncertain turn"
			var handle *OperationHandle
			handle, err = NewSubmission("s", SubmissionRequest{Content: &text})
			if err != nil {
				r.Fatal(err)
			}
			identity = handle.ID()
			var sent SendResult
			sent, err = SubmitOperation(context.Background(), conn, handle)
			if err == nil && sent.OperationID != identity {
				r.Fatalf("recovered input %s, admitted %s", sent.OperationID, identity)
			}
		case "sign-in":
			identity = "login-" + strconv.Itoa(rapid.IntRange(0, 1<<30).Draw(r, "login"))
			var started StartedSignIn
			started, err = StartSignInWithID(context.Background(), conn, identity, "provider", "", nil)
			if err == nil && started.ID != identity {
				r.Fatalf("recovered sign-in %s, admitted %s", started.ID, identity)
			}
		}
		if err != nil {
			r.Fatalf("%s after %s acknowledgement: %v", kind, fault, err)
		}
		fake.mu.Lock()
		defer fake.mu.Unlock()
		if len(fake.admission) == 0 || len(fake.admission) > 2 {
			r.Fatalf("sent %d admissions", len(fake.admission))
		}
		for _, admission := range fake.admission[1:] {
			if admission != fake.admission[0] {
				r.Fatalf("replay changed the admitted intent: %q", fake.admission)
			}
		}
		if !strings.Contains(fake.admission[0], identity) {
			r.Fatalf("admission %q is not resource %s", fake.admission[0], identity)
		}
		if fault == ackHideReceipt && kind != "sign-in" {
			path := strings.Fields(fake.admission[0])[0]
			if want := []string{"PUT " + path, "GET " + path, "PUT " + path, "GET " + path}; kind == "creation" && !slices.Equal(fake.requests, want) {
				r.Fatalf("unknown receipt did not replay the original once: %v", fake.requests)
			}
		}
	})
}

// Cancelling after admission keeps both the cancellation and the operation's
// identity, so the caller can still resolve what the daemon admitted.
func TestCancellationAfterAdmissionKeepsTheUncertainOperation(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackCancel)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	handle, err := NewCreation(CreateSessionRequest{Workspace: "/work"})
	if err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, createErr := CreateSessionOperation(ctx, conn, handle)
		result <- createErr
	}()
	select {
	case <-fake.admitted:
		cancel()
	case <-time.After(10 * time.Second):
		t.Fatal("creation was not admitted")
	}
	err = <-result
	uncertain, ok := errors.AsType[*UncertainOutcomeError](err)
	if !ok || uncertain.Handle == nil || !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation lost its cause or operation: %v", err)
	}
	if created, err := ResolveCreation(t.Context(), conn, uncertain.Handle); err != nil || created.ID != handle.ID() {
		t.Fatalf("resolve the admitted creation: %+v %v", created, err)
	}
}

// An expired receipt leaves the outcome uncertain; a rejected creation's
// decision is authoritative and resolves to the same refusal with no session.
func TestCreationReceiptExpiryAndRejection(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackExpired)
	_, err := CreateSession(t.Context(), conn, CreateSessionRequest{Workspace: "/work"})
	if _, ok := errors.AsType[*UncertainOutcomeError](err); !ok || !IsOperationExpired(err) {
		t.Fatalf("expired receipt: %v", err)
	}

	fake.reset(ackRejected)
	handle, err := NewCreation(CreateSessionRequest{Workspace: "/work", Provider: "missing"})
	if err != nil {
		t.Fatal(err)
	}
	_, err = CreateSessionOperation(t.Context(), conn, handle)
	initial, ok := errors.AsType[*APIError](err)
	if !ok || initial.StatusCode != http.StatusBadRequest {
		t.Fatalf("rejected creation: %v", err)
	}
	created, err := ResolveCreation(t.Context(), conn, handle)
	recovered, ok := errors.AsType[*APIError](err)
	if !ok || recovered.StatusCode != initial.StatusCode || created.ID != "" {
		t.Fatalf("resolve rejected creation: %+v %v", created, err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.admission) != 1 {
		t.Fatalf("rejected creation was replayed: %v", fake.admission)
	}
}

// A hook created without its generated secret in the acknowledgement cannot
// show the secret, so the outcome is uncertain and the creation is not sent
// again. The fake is unchecked because the daemon always returns the secret.
func TestWebhookCreationWithoutItsSecretIsUncertainAndNotReplayed(t *testing.T) {
	var posts atomic.Int32
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/extensions/webhooks/hooks" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
		}
		posts.Add(1)
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{"resource":{"url":"/extensions/webhooks/hooks/hook-1?view=configuration","etag":"\"hook-revision-1\"","value":{"id":"hook-1","name":"ci","session_id":"s","enabled":true,"signature_header":"x-custom-signature","signature_prefix":"sha256=","revision":"hook-revision-1"}},"notification":{"state":"not_requested","code":null,"detail":null}}`)
	})
	header, prefix := "x-custom-signature", "sha256="
	result, err := CreateWebhook(t.Context(), conn, WebhookCreateRequest{SessionID: "s", Name: "ci", SignatureHeader: &header, SignaturePrefix: &prefix})
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain || result != nil || posts.Load() != 1 {
		t.Fatalf("missing secret: result=%+v err=%v posts=%d", result, err, posts.Load())
	}
}

// A lost Daybreak Blue acknowledgement recovers only a Blue session: finding a
// Standard creation at the same ID is a conflict, not the admitted session,
// and the creation is not sent again.
func TestLostBlueAcknowledgementRefusesAStandardSessionAtItsID(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackDrop)
	fake.standardOnly = true
	_, err := CreateSession(t.Context(), conn, CreateSessionRequest{Workspace: "/work", CyberAccess: "daybreak_blue"})
	if api, ok := errors.AsType[*APIError](err); !ok || api.Code != "creation_conflict" {
		t.Fatalf("a Standard session recovered a Blue creation: %v", err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.admission) != 1 {
		t.Fatalf("conflicting creation was replayed: %v", fake.admission)
	}
}
