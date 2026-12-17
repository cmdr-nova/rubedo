package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/testwire"
)

func TestPersonaRequestsUseScopedRoutesAndObservedETags(t *testing.T) {
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests = append(requests, r.Method+" "+r.URL.RequestURI())
		switch r.Method {
		case http.MethodGet:
			w.Header().Set("ETag", `"persona-1"`)
			if r.URL.Path == "/extensions/personas/items/reviewer/export" {
				_ = json.NewEncoder(w).Encode(map[string]string{"filename": "reviewer.md", "content": "# Reviewer"})
				return
			}
			if r.URL.Path == "/extensions/personas/items/reviewer" {
				_ = json.NewEncoder(w).Encode(map[string]any{"id": "reviewer", "revision": 1, "name": "Reviewer", "description": "", "workspace": "/work/a", "model": nil, "effort": nil, "source": "/work/a/.albedo/personas/reviewer.md", "instructions": "Look carefully", "includes": []string{}, "archived": false})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}})
		case http.MethodPost:
			var body protocol.PersonaImport
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if body.Path != "/tmp/reviewer.md" || body.Workspace != "/work/a" {
				t.Errorf("import payload %+v", body)
			}
			if r.Header.Get("If-Match") != `"persona-1"` {
				t.Errorf("missing observed If-Match: %q", r.Header.Get("If-Match"))
			}
			w.Header().Set("ETag", `"persona-2"`)
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "reviewer", "revision": 2, "name": "Reviewer", "description": "", "workspace": "/work/a", "model": nil, "effort": nil, "source": "/work/a/.albedo/personas/reviewer.md", "instructions": "Look carefully", "includes": []string{}, "archived": false})
		case http.MethodDelete:
			if r.Header.Get("If-Match") != `"persona-2"` {
				t.Errorf("missing observed delete condition")
			}
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer server.Close()
	conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if _, err := ListPersonas(t.Context(), conn, "/work/a"); err != nil {
		t.Fatal(err)
	}
	_, etag, err := GetPersona(t.Context(), conn, "/work/a", "reviewer")
	if err != nil || etag != `"persona-1"` {
		t.Fatalf("detail etag %q: %v", etag, err)
	}
	exported, err := ExportPersona(t.Context(), conn, "/work/a", "reviewer")
	if err != nil || exported.Filename != "reviewer.md" {
		t.Fatalf("export %+v: %v", exported, err)
	}
	_, next, err := ImportPersona(t.Context(), conn, "/work/a", "/tmp/reviewer.md", etag)
	if err != nil || next != `"persona-2"` {
		t.Fatalf("import etag %q: %v", next, err)
	}
	if err = ArchivePersona(t.Context(), conn, "/work/a", "reviewer", next); err != nil {
		t.Fatal(err)
	}
	want := []string{"GET /extensions/personas/items?workspace=%2Fwork%2Fa", "GET /extensions/personas/items/reviewer?workspace=%2Fwork%2Fa", "GET /extensions/personas/items/reviewer/export?workspace=%2Fwork%2Fa", "POST /extensions/personas/import", "DELETE /extensions/personas/items/reviewer?workspace=%2Fwork%2Fa"}
	if len(requests) != len(want) {
		t.Fatalf("requests %q", requests)
	}
	for i := range want {
		if requests[i] != want[i] {
			t.Errorf("request %d = %q, want %q", i, requests[i], want[i])
		}
	}
}

// A real daemon emits valid reload outcomes; these transport fixtures catch a
// local wrapper bypassing the generated protocol's required-field validation.
func TestPersonaReloadRejectsMalformedWireOutcomes(t *testing.T) {
	for _, body := range []string{`{}`, `{"imported":null,"unchanged":[],"conflicts":[],"errors":[]}`, `{"imported":[],"unchanged":[],"conflicts":[{}],"errors":[]}`} {
		t.Run(body, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(body))
			}))
			defer server.Close()
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			if _, err := ReloadPersonas(t.Context(), conn, "/work/a"); err == nil {
				t.Fatal("catalog reload accepted malformed outcome")
			}
			if _, err := ReloadSession(t.Context(), conn, "session", ReloadRequest{Target: "personas"}); err == nil {
				t.Fatal("session reload accepted malformed persona outcome")
			}
		})
	}
}

// Only the wire boundary can catch sending the catalog lookup workspace rather
// than the selected definition's scope, or issuing an unconditioned save.
func TestPersonaSaveUsesExactScopeAndConditionWithoutRecovery(t *testing.T) {
	for _, tc := range []struct {
		name, workspace, observed, code string
		status                          int
	}{
		{name: "create global", status: http.StatusOK},
		{name: "replace workspace", workspace: "/work/β?a=b&c", observed: `"persona-5"`, status: http.StatusOK},
		{name: "stale revision", observed: `"persona-2"`, code: "precondition_failed", status: http.StatusPreconditionFailed},
		{name: "stale authentication", observed: `"persona-5"`, code: "authentication_required", status: http.StatusUnauthorized},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := "codex/test"
			draft := PersonaWrite{
				Workspace: "/not the authoritative scope", Name: "Reviewer", Description: "Checks changes",
				Model: &model, Body: "Inspect the diff.\r\n", Includes: []string{"baseline.md", "../notes/review.md"},
			}
			if tc.observed == "" {
				draft.Includes = nil
			}
			wantPayload := draft
			wantPayload.Workspace = tc.workspace
			if wantPayload.Includes == nil {
				wantPayload.Includes = []string{}
			}
			var calls, rediscoveries atomic.Int32
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.Method != http.MethodPut || r.URL.RequestURI() != "/extensions/personas/items/reviewer" {
					t.Errorf("unexpected route: %s %s", r.Method, r.URL.RequestURI())
				}
				wantNone := ""
				if tc.observed == "" {
					wantNone = "*"
				}
				if r.Header.Get("If-Match") != tc.observed || r.Header.Get("If-None-Match") != wantNone {
					t.Errorf("incorrect preconditions: If-Match %q, If-None-Match %q", r.Header.Get("If-Match"), r.Header.Get("If-None-Match"))
				}
				var sent PersonaWrite
				if err := json.NewDecoder(r.Body).Decode(&sent); err != nil || !reflect.DeepEqual(sent, wantPayload) {
					t.Errorf("payload %+v, want %+v: %v", sent, wantPayload, err)
				}
				if tc.status != http.StatusOK {
					testwire.WriteProblem(w, tc.status, tc.code, "fixture refusal")
					return
				}
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("ETag", `"persona-6"`)
				_ = json.NewEncoder(w).Encode(savedPersonaFixture(tc.workspace))
			})
			conn.rediscover = func(context.Context) (ConnectionSnapshot, error) {
				rediscoveries.Add(1)
				return ConnectionSnapshot{}, errors.New("unexpected rediscovery")
			}
			saved, nextETag, err := SavePersona(t.Context(), conn, tc.workspace, "reviewer", tc.observed, draft)
			if tc.status == http.StatusOK {
				if err != nil || nextETag != `"persona-6"` || !reflect.DeepEqual(saved, savedPersonaFixture(tc.workspace)) {
					t.Fatalf("saved %+v with %q: %v", saved, nextETag, err)
				}
			} else if api, ok := errors.AsType[*APIError](err); !ok || api.StatusCode != tc.status || api.Code != tc.code || nextETag != "" {
				t.Fatalf("expected unretried %d %s refusal, got %v and ETag %q", tc.status, tc.code, err, nextETag)
			}
			if calls.Load() != 1 || rediscoveries.Load() != 0 {
				t.Fatalf("save issued %d requests and %d rediscoveries", calls.Load(), rediscoveries.Load())
			}
		})
	}
}

// A missing validator intentionally violates the daemon's successful response
// contract. The caller must reconcile rather than assume it can replace a head.
func TestPersonaSaveMissingResponseETagIsUncertain(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(savedPersonaFixture(""))
	})
	_, nextETag, err := SavePersona(t.Context(), conn, "", "reviewer", "", PersonaWrite{Name: "Reviewer", Body: "Inspect the diff."})
	protocolErr, invalid := errors.AsType[*ProtocolError](err)
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain || !invalid || protocolErr.Code != "invalid_response" || nextETag != "" {
		t.Fatalf("save without response ETag yielded %q, %T: %v", nextETag, err, err)
	}
}

func TestPersonaCreationDefaultsSerializeOnlyWhenSelectedAndRespectExplicitModel(t *testing.T) {
	effort := "high"
	for _, test := range []struct {
		wantProvider any
		wantModel    any
		wantEffort   any
		name         string
		personaModel string
		provider     string
		model        string
		selected     bool
		explicit     bool
	}{
		{name: "no persona selected", personaModel: "codex/gpt-6.1-sol"},
		{name: "qualified human default", selected: true, personaModel: "codex/gpt-6.1-sol", wantProvider: "codex", wantModel: "gpt-6.1-sol", wantEffort: "high"},
		{name: "bare human default keeps profile", selected: true, personaModel: "gpt-6.1-sol", wantModel: "gpt-6.1-sol", wantEffort: "high"},
		{name: "explicit creation model wins", selected: true, explicit: true, personaModel: "codex/gpt-6.1-sol", provider: "anthropic", model: "claude-sonnet", wantProvider: "anthropic", wantModel: "claude-sonnet", wantEffort: "high"},
	} {
		t.Run(test.name, func(t *testing.T) {
			request := CreateSessionRequest{Workspace: "/project"}
			if test.explicit {
				request.Provider, request.Model = test.provider, test.model
			}
			if test.selected {
				definition := PersonaDefinition{Model: &test.personaModel, Effort: &effort}
				if err := ApplyPersonaDefaults(definition, &request, test.explicit); err != nil {
					t.Fatal(err)
				}
			}
			payload := captureCreationPayload(t, request)
			if payload["provider_profile"] != test.wantProvider || payload["model"] != test.wantModel || payload["effort"] != test.wantEffort {
				t.Fatalf("creation payload defaults = profile:%v model:%v effort:%v", payload["provider_profile"], payload["model"], payload["effort"])
			}
		})
	}
}

func captureCreationPayload(t *testing.T, request CreateSessionRequest) map[string]any {
	t.Helper()
	var payload map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut || !strings.HasPrefix(r.URL.Path, "/sessions/") {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
		}
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Errorf("decode create payload: %v", err)
		}
		testwire.WriteProblem(w, http.StatusBadRequest, "captured", "payload captured")
	}))
	defer server.Close()
	conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if _, err := CreateSession(t.Context(), conn, request); err == nil {
		t.Fatal("expected the payload-capture refusal")
	}
	return payload
}

func TestSelectSessionPersonaDefaultsPatchModelOnlyOnOptIn(t *testing.T) {
	for _, modelCase := range []struct {
		name        string
		model       string
		wantModel   string
		wantProfile string
	}{
		{name: "qualified", model: "codex/gpt-6.1-sol", wantProfile: "codex", wantModel: "gpt-6.1-sol"},
		{name: "bare", model: "gpt-6.1-sol", wantModel: "gpt-6.1-sol"},
	} {
		for _, applyDefaults := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/defaults-%v", modelCase.name, applyDefaults), func(t *testing.T) {
				var patch map[string]any
				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch {
					case r.Method == http.MethodGet && r.URL.Path == "/extensions/personas/items/reviewer":
						w.Header().Set("ETag", `"persona-1"`)
						_ = json.NewEncoder(w).Encode(map[string]any{
							"id": "reviewer", "revision": 1, "name": "Reviewer", "description": "",
							"workspace": "/project", "model": modelCase.model, "effort": "high",
							"source": "/project/.albedo/personas/reviewer.md", "instructions": "Review carefully",
							"includes": []string{}, "archived": false, "compaction": nil,
						})
					case r.Method == http.MethodPatch && r.URL.Path == "/sessions/session/configuration":
						if err := json.NewDecoder(r.Body).Decode(&patch); err != nil {
							t.Errorf("decode configuration patch: %v", err)
						}
						_ = json.NewEncoder(w).Encode(map[string]any{
							"application": map[string]any{"desired_revision": "composition-1", "loaded_revision": nil, "needs_reload": true},
							"resource": map[string]any{
								"etag": `"next"`, "url": "/sessions/session/configuration",
								"value": map[string]any{
									"assistant_name": "Reviewer", "effort": "high", "fast": false, "id": "session",
									"model": "gpt-6.1-sol", "name": nil,
									"preferences": map[string]any{"archived": false, "pin_order": nil, "pinned": false},
									"prompts":     nil, "provider_profile": "codex", "revision": "config-2",
									"selection": map[string]any{"extensions": map[string]any{}, "instructions": map[string]any{}, "mcp": map[string]any{}, "skills": map[string]any{}},
									"workspace": "/project", "context_window": nil, "cyber_access": nil,
								},
							},
						})
					default:
						t.Errorf("unexpected request %s %s", r.Method, r.URL)
						http.NotFound(w, r)
					}
				}))
				defer server.Close()
				conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
				session := Session{ID: "session", Workspace: "/project", ETag: `"old"`}
				if _, err := SelectSessionPersona(t.Context(), conn, session, "reviewer", applyDefaults); err != nil {
					t.Fatal(err)
				}
				if applyDefaults {
					if got := patch["model"]; got != modelCase.wantModel {
						t.Errorf("model = %v, want %s", got, modelCase.wantModel)
					}
					if modelCase.wantProfile != "" {
						if got := patch["provider_profile"]; got != modelCase.wantProfile {
							t.Errorf("provider_profile = %v, want %s", got, modelCase.wantProfile)
						}
					} else if _, exists := patch["provider_profile"]; exists {
						t.Errorf("bare model patch inferred provider_profile=%v", patch["provider_profile"])
					}
					if got := patch["effort"]; got != "high" {
						t.Errorf("effort = %v, want high", got)
					}
				} else {
					for _, field := range []string{"provider_profile", "model", "effort"} {
						if _, exists := patch[field]; exists {
							t.Errorf("opt-out patch unexpectedly included %s=%v", field, patch[field])
						}
					}
				}
			})
		}
	}
}

func savedPersonaFixture(workspace string) PersonaDefinition {
	body := "Inspect the diff.\r\n"
	return PersonaDefinition{
		Workspace: workspace, ID: "reviewer", Revision: 6, Name: "Reviewer", Body: &body,
		Source: "/work/.albedo/personas/reviewer.md", Includes: []string{"../notes/review.md", "baseline.md"},
		Instructions: "Notes\n\nBaseline\n\n" + body,
	}
}
