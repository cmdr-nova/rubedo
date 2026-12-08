package app

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/property"
	"albedo/cli/internal/testwire"

	"pgregory.net/rapid"
)

// promptSelectionDaemon serves two profiles, a in front, offering x and y,
// and records every configuration write. It refuses the turn itself, which
// these tests never need to run.
type promptSelectionDaemon struct {
	mu      sync.Mutex
	patches []map[string]any
	writes  []string
	inputs  int
}

func (fake *promptSelectionDaemon) serve(w http.ResponseWriter, r *http.Request) {
	const id = promptSelectionSession
	body, _ := io.ReadAll(r.Body)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if r.Method != http.MethodGet {
		fake.writes = append(fake.writes, r.Method+" "+r.URL.Path)
	}
	configuration := testwire.Session(id, testwire.GenerationA, 0)["configuration_resource"].(map[string]any)
	switch {
	case r.URL.Path == "/server":
		_, _ = io.WriteString(w, testwire.Server)
	case r.URL.Path == "/settings":
		settings := testwire.Settings()
		providers := settings["providers"].(map[string]any)
		profile := func(model string) map[string]any {
			return map[string]any{"extension": "openai", "endpoint": "http://127.0.0.1:1/v1", "protocol": "chat_completions", "model": model, "effort": nil, "image_edge": nil, "account_id": nil, "account_ids": nil, "rotation": "failover", "project": nil, "location": nil, "has_key": true}
		}
		providers["default_profile"] = "a"
		providers["profiles"] = map[string]any{"a": profile("x"), "b": profile("y")}
		if err := json.NewEncoder(w).Encode(settings); err != nil {
			return
		}
	case r.URL.Path == "/models":
		offered := map[string]string{"a": "x", "b": "y"}[r.URL.Query().Get("provider_profile")]
		if err := json.NewEncoder(w).Encode(map[string]any{"items": []any{testwire.Model(offered)}, "next": nil}); err != nil {
			return
		}
	case r.URL.Path == "/sessions/"+id+"/configuration" && r.Method == http.MethodGet:
		w.Header().Set("ETag", configuration["etag"].(string))
		if err := json.NewEncoder(w).Encode(configuration["value"]); err != nil {
			return
		}
	case r.URL.Path == "/sessions/"+id+"/configuration" && r.Method == http.MethodPatch:
		var patch map[string]any
		_ = json.Unmarshal(body, &patch)
		fake.patches = append(fake.patches, patch)
		w.Header().Set("ETag", `"revision-b"`)
		if err := json.NewEncoder(w).Encode(map[string]any{"resource": map[string]any{"url": configuration["url"], "etag": `"revision-b"`, "value": configuration["value"]}, "application": map[string]any{"desired_revision": "composition-a", "loaded_revision": nil, "needs_reload": false}}); err != nil {
			return
		}
	case r.URL.Path == "/sessions/"+id || r.URL.Path == "/sessions/"+id+"/events":
		w.Header().Set("Content-Type", "text/event-stream")
		testwire.WriteBatch(w, map[string]any{"generation": testwire.GenerationA, "cursor": 0, "snapshot": testwire.Session(id, testwire.GenerationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
		w.(http.Flusher).Flush()
		fake.mu.Unlock()
		<-r.Context().Done()
		fake.mu.Lock()
	case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/sessions/"+id+"/inputs/"):
		fake.inputs++
		testwire.WriteProblem(w, http.StatusBadRequest, "fixture_blocked", "the fixture runs no turns")
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
	}
}

const promptSelectionSession = "019c1234-5678-7000-8000-0000000000aa"

// --model and --cyber-access on an existing session change only that
// session, in one configuration write that carries the provider, the model,
// and the access mode together. With neither flag nothing is written, and the
// default profile is never touched.
func TestPromptSelectsAnExistingSessionsModelInOneWrite(t *testing.T) {
	fake := &promptSelectionDaemon{}
	server := testwire.NewDaemon(t, http.HandlerFunc(fake.serve))
	service := Service{Connect: func(ctx context.Context) (*daemon.Connection, error) {
		return daemon.Attach(ctx, daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	}}
	// a offers only x and b only y, so a/y names a model its provider lacks.
	models := map[string][2]string{"": {}, "a/x": {"a", "x"}, "b/y": {"b", "y"}, "y": {"b", "y"}}
	property.Check(t, func(r *rapid.T) {
		model := rapid.SampledFrom([]string{"", "a/x", "b/y", "y", "a/y"}).Draw(r, "model")
		var access *string
		switch rapid.IntRange(0, 2).Draw(r, "access") {
		case 1:
			access = new("")
		case 2:
			access = new("daybreak_blue")
		}
		fake.mu.Lock()
		fake.patches, fake.writes, fake.inputs = nil, nil, 0
		fake.mu.Unlock()
		_, err := service.RunPrompt(context.Background(), PromptOptions{Prompt: "never runs", SessionID: promptSelectionSession, Model: model, CyberAccess: access})
		if err == nil {
			r.Fatal("the fixture's refused turn succeeded")
		}
		fake.mu.Lock()
		defer fake.mu.Unlock()
		for _, write := range fake.writes {
			if strings.Contains(write, "/settings") {
				r.Fatalf("prompt wrote %s", write)
			}
		}
		if model == "a/y" {
			if len(fake.writes) != 0 {
				r.Fatalf("an unoffered model still wrote %v", fake.writes)
			}
			return
		}
		if model == "" && access == nil {
			if len(fake.patches) != 0 || fake.inputs != 1 {
				r.Fatalf("no flag still changed the session: %v", fake.patches)
			}
			return
		}
		if len(fake.patches) != 1 || fake.inputs != 1 {
			r.Fatalf("selection took %d writes, then %d inputs: %v (%v)", len(fake.patches), fake.inputs, fake.patches, err)
		}
		patch := fake.patches[0]
		if want := models[model]; model != "" && (patch["provider_profile"] != want[0] || patch["model"] != want[1]) {
			r.Fatalf("model %s became %v", model, patch)
		}
		if model == "" && (patch["model"] != nil || patch["provider_profile"] != nil) {
			r.Fatalf("access alone changed the model: %v", patch)
		}
		value, present := patch["cyber_access"]
		switch {
		case access == nil && present:
			r.Fatalf("unrequested access written: %v", patch)
		case access != nil && !present:
			r.Fatalf("access left out of the selection: %v", patch)
		case access != nil && *access == "" && value != nil:
			r.Fatalf("standard access written as %v", value)
		case access != nil && *access != "" && value != *access:
			r.Fatalf("access written as %v", value)
		}
	})
}
