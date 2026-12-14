package acp

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/google/jsonschema-go/jsonschema"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"

	sdk "github.com/coder/acp-go-sdk"
)

func TestPinnedSchema(t *testing.T) {
	data, err := os.ReadFile("testdata/acp-schema-v" + sdk.SchemaVersion + ".json")
	if err != nil {
		t.Fatal(err)
	}
	var root map[string]json.RawMessage
	if err := json.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}

	s, backend := testSession(t)
	s.settings = app.ACPSettings{
		Models:     []string{"fixture/model", "other/model"},
		Model:      "fixture/model",
		Efforts:    map[string][]string{"fixture/model": {"high"}},
		Effort:     "high",
		Windows:    map[string][]int{"fixture/model": {100000}},
		Strategies: []string{"rolling"},
	}
	s.compactionEnabled = true
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 200000
	s.adapter.respond(json.RawMessage("1"), initialize("test"), nil)
	for _, event := range []daemon.StreamEvent{
		{Type: daemon.EventUser, Source: "chat", EntryID: "user", Text: "question"},
		{Type: daemon.EventMessage, EntryID: "message", Text: "answer"},
		{Type: daemon.EventThinking, EntryID: "thought", Text: "thinking"},
		{Type: daemon.EventTool, ProgressCallID: "call", ToolName: "run", ToolStatus: "completed", ToolResult: "done"},
		{Type: daemon.EventTool, ProgressCallID: "failed", ToolName: "run", ToolStatus: "failed", ToolResult: "failed"},
		{Type: daemon.EventUsage, Usage: &daemon.Usage{PromptTokens: new(1000), Spent: &daemon.Cost{Usd: 0.01, Basis: daemon.BasisCharged}}},
	} {
		if err := s.replay(event); err != nil {
			t.Fatal(err)
		}
	}
	s.update(progressedTool("running"))
	s.compacted(daemon.StreamEvent{Type: daemon.EventCompacted, Sequence: 4, Summary: "kept context"})
	s.notices = true
	s.notice("Warning: MCP server 'gone' is unavailable", "acp-notice-5")
	s.advertiseCommands([]daemon.SessionCommand{{Name: "/research", SkillName: "research", Description: "Research a topic"}})
	s.publishTitle("Test title")
	s.publishTitle("")
	s.update(sdk.SessionUpdatePlan{SessionUpdate: string(updatePlan), Entries: []sdk.PlanEntry{{Content: "Test updates", Priority: "medium", Status: "pending"}}})
	s.observation = buffering
	if err := s.load(request{ID: json.RawMessage("2")}); err != nil {
		t.Fatal(err)
	}
	s.adapter.respond(json.RawMessage("3"), nil, problem(-32603, "observation_uncertain", "lost"))
	<-s.adapter.writer.flush()
	responseSchemas := map[float64]string{1: "InitializeResponse", 2: "LoadSessionResponse", 3: "Error"}
	for len(backend.written) > 0 {
		var wire map[string]any
		if err := json.Unmarshal(<-backend.written, &wire); err != nil {
			t.Fatal(err)
		}
		name := ""
		var value any
		switch wire["method"] {
		case "session/update":
			name = "SessionUpdate"
			value = wire["params"].(map[string]any)["update"]
		default:
			id, ok := wire["id"].(float64)
			if !ok {
				t.Fatalf("response has no numeric test ID: %v", wire)
			}
			name = responseSchemas[id]
			if name == "" {
				t.Fatalf("no expected response schema for ID %v", id)
			}
			if name == "Error" {
				value = wire["error"]
			} else {
				value = wire["result"]
			}
		}
		t.Run(name, func(t *testing.T) {
			wrapper := map[string]any{"$defs": root["$defs"], "$ref": "#/$defs/" + name}
			encoded, _ := json.Marshal(wrapper)
			var schema jsonschema.Schema
			if err := json.Unmarshal(encoded, &schema); err != nil {
				t.Fatal(err)
			}
			resolved, err := schema.Resolve(nil)
			if err != nil {
				t.Fatal(err)
			}
			if err := resolved.Validate(value); err != nil {
				t.Fatal(err)
			}
		})
	}
}
