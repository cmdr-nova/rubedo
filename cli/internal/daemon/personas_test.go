package daemon

import (
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"albedo/cli/internal/daemon/protocol"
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
