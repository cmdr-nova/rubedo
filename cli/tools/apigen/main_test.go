package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/getkin/kin-openapi/openapi3"
	"go.yaml.in/yaml/v3"
)

// TestArtifactDetailContract catches the closed-base allOf contradiction
// that no generated type can express: Artifact forbade the history field
// that ArtifactDetail requires, so every real detail response was invalid.
// It also checks three flow-style schemas whose descriptions once parsed into
// accidental schema keys, without requiring particular description wording.
func TestArtifactDetailContract(t *testing.T) {
	rawDocument := readContractDocument(t)
	assertDescription(t, rawDocument,
		"components", "schemas", "TransferRunsThere", "properties", "name")
	assertDescription(t, rawDocument,
		"components", "schemas", "TransferManifest", "properties", "segments", "items", "properties", "digest")
	assertDescription(t, rawDocument,
		"components", "schemas", "TransferStatus", "properties", "session_id")

	document := loadContract(t, rawDocument)
	detail := document.Components.Schemas["ArtifactDetail"]
	if detail == nil || detail.Value == nil {
		t.Fatal("ArtifactDetail schema is missing")
	}

	complete := artifactDetailExample(t)
	if err := detail.Value.VisitJSON(complete); err != nil {
		t.Fatalf("complete flat artifact detail should validate: %v", err)
	}

	incomplete := artifactDetailExample(t)
	delete(incomplete, "history")
	if err := detail.Value.VisitJSON(incomplete); err == nil {
		t.Fatal("artifact detail without required history should not validate")
	}
}

func readContractDocument(t *testing.T) map[string]any {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "openapi.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var document map[string]any
	if err := yaml.Unmarshal(data, &document); err != nil {
		t.Fatal(err)
	}
	return document
}

// loadContract mirrors the generator's loader input: the canonical 3.2
// document with only its declared version lowered to the 3.1 the loader
// supports, before any lossy Go projection.
func loadContract(t *testing.T, document map[string]any) *openapi3.T {
	t.Helper()
	document["openapi"] = "3.1.0"
	data, err := json.Marshal(document)
	if err != nil {
		t.Fatal(err)
	}
	loaded, err := openapi3.NewLoader().LoadFromData(data)
	if err != nil {
		t.Fatal(err)
	}
	return loaded
}

func assertDescription(t *testing.T, document map[string]any, path ...string) {
	t.Helper()
	node := document
	for _, key := range path {
		child, ok := node[key].(map[string]any)
		if !ok {
			t.Fatalf("schema path %v is missing at %q", path, key)
		}
		node = child
	}
	if description, ok := node["description"].(string); !ok || description == "" {
		t.Fatalf("description at %v must be a nonempty string, got %v", path, node["description"])
	}
	data, err := json.Marshal(node)
	if err != nil {
		t.Fatal(err)
	}
	var schema openapi3.Schema
	if err := json.Unmarshal(data, &schema); err != nil {
		t.Fatalf("invalid schema at %v: %v", path, err)
	}
	if err := schema.Validate(t.Context()); err != nil {
		t.Fatalf("invalid schema at %v: %v", path, err)
	}
}

func artifactDetailExample(t *testing.T) map[string]any {
	t.Helper()
	var example map[string]any
	err := json.Unmarshal([]byte(`{
		"id": "abc123def456",
		"key": "0123456789abcdef0123456789abcdef",
		"title": "Report",
		"version": 1,
		"versions": 1,
		"entry": "index.html",
		"session_id": "session-1",
		"session_name": "Session",
		"session_deleted": false,
		"workspace": "/tmp/workspace",
		"created_at": 1,
		"updated_at": 2,
		"bytes": 123,
		"history": [{
			"version": 1,
			"entry": "index.html",
			"created_at": 1,
			"cell_id": "cell-1",
			"files": [{"path": "index.html", "size": 123}],
			"bytes": 123
		}]
	}`), &example)
	if err != nil {
		t.Fatal(err)
	}
	return example
}
