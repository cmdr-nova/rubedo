package testwire

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/google/jsonschema-go/jsonschema"
	"go.yaml.in/yaml/v3"
)

// Contract validates values against the schemas of docs/openapi.yaml. The
// end-to-end suite checks live daemon responses with it, and the
// openapi_encodings contract checks the daemon's encoders with it directly.
type Contract struct {
	Document map[string]any
	defs     map[string]any
	schemas  map[string]*jsonschema.Resolved
	mu       sync.Mutex
}

// LoadContract reads docs/openapi.yaml under the repository root.
func LoadContract(root string) (*Contract, error) {
	data, err := fs.ReadFile(os.DirFS(filepath.Clean(root)), "docs/openapi.yaml")
	if err != nil {
		return nil, err
	}
	var document map[string]any
	if err := yaml.Unmarshal(data, &document); err != nil {
		return nil, err
	}
	var defs map[string]any
	if components, ok := document["components"].(map[string]any); ok {
		if schemas, ok := components["schemas"].(map[string]any); ok {
			defs, _ = schemaReferences(schemas).(map[string]any)
		}
	}
	return &Contract{Document: document, defs: defs, schemas: make(map[string]*jsonschema.Resolved)}, nil
}

// Dereference follows a local `$ref`, or answers the value itself.
func (contract *Contract) Dereference(value map[string]any) map[string]any {
	if reference, ok := value["$ref"].(string); ok {
		var current any = contract.Document
		for part := range strings.SplitSeq(strings.TrimPrefix(reference, "#/"), "/") {
			node, ok := current.(map[string]any)
			if !ok {
				return value
			}
			current = node[strings.ReplaceAll(strings.ReplaceAll(part, "~1", "/"), "~0", "~")]
		}
		if resolved, ok := current.(map[string]any); ok {
			return resolved
		}
	}
	return value
}

func schemaReferences(value any) any {
	switch value := value.(type) {
	case map[string]any:
		result := make(map[string]any, len(value))
		for key, child := range value {
			if key == "$ref" {
				if ref, ok := child.(string); ok {
					result[key] = strings.Replace(ref, "#/components/schemas/", "#/$defs/", 1)
					continue
				}
			}
			result[key] = schemaReferences(child)
		}
		return result
	case []any:
		result := make([]any, len(value))
		for index, child := range value {
			result[index] = schemaReferences(child)
		}
		return result
	default:
		return value
	}
}

func (contract *Contract) collectRefDef(value any, needed map[string]any) {
	ref, ok := value.(string)
	if !ok || !strings.HasPrefix(ref, "#/$defs/") {
		return
	}
	name, _, _ := strings.Cut(strings.TrimPrefix(ref, "#/$defs/"), "/")
	if _, seen := needed[name]; seen {
		return
	}
	if def, exists := contract.defs[name]; exists {
		needed[name] = def
		contract.collectReachableDefs(def, needed)
	}
}

func (contract *Contract) collectReachableDefs(node any, needed map[string]any) {
	switch node := node.(type) {
	case map[string]any:
		for key, child := range node {
			if key == "$ref" {
				contract.collectRefDef(child, needed)
				continue
			}
			contract.collectReachableDefs(child, needed)
		}
	case []any:
		for _, child := range node {
			contract.collectReachableDefs(child, needed)
		}
	}
}

func (contract *Contract) reachableDefs(root any) map[string]any {
	needed := map[string]any{}
	contract.collectReachableDefs(root, needed)
	return needed
}

// Validate checks value, decoded from JSON, against schema, which may refer
// to any component schema.
func (contract *Contract) Validate(schema map[string]any, value any) error {
	encoded, err := json.Marshal(schema)
	if err != nil {
		return err
	}
	key := string(encoded)
	contract.mu.Lock()
	resolved := contract.schemas[key]
	if resolved == nil {
		root, ok := schemaReferences(schema).(map[string]any)
		if !ok {
			err = errors.New("resolved schema is not an object")
		} else {
			if needed := contract.reachableDefs(root); len(needed) > 0 {
				root["$defs"] = needed
			}
			root["$schema"] = "https://json-schema.org/draft/2020-12/schema"
			encoded, err = json.Marshal(root)
			var parsed jsonschema.Schema
			if err == nil {
				err = json.Unmarshal(encoded, &parsed)
			}
			if err == nil {
				resolved, err = parsed.Resolve(nil)
			}
			if err == nil {
				contract.schemas[key] = resolved
			}
		}
	}
	contract.mu.Unlock()
	if err != nil {
		return err
	}
	return resolved.Validate(value)
}

// ValidateComponent checks value against the component schema `name`.
func (contract *Contract) ValidateComponent(name string, value any) error {
	return contract.Validate(map[string]any{"$ref": "#/components/schemas/" + name}, value)
}
