// Package personas implements the persona catalog editor and selection picker.
package personas

import (
	"errors"
	"fmt"
	"io"
	"strings"
	"unicode/utf8"

	"go.yaml.in/yaml/v3"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

// Allow a full 1 MiB authored body and a separate budget for YAML-escaped
// metadata and include paths. A catalog draft is not a file-import payload.
const (
	maxPersonaFrontmatterBytes = 1 << 20
	// maxDocumentBytes bounds a document read from an editor, including frontmatter.
	maxDocumentBytes = (1 << 20) + maxPersonaFrontmatterBytes + 10 // Two CRLF delimiter lines.
)

type personaFrontmatter struct {
	Name        string                            `yaml:"name"`
	Description string                            `yaml:"description"`
	Model       *string                           `yaml:"model"`
	Effort      *string                           `yaml:"effort"`
	Compaction  *protocol.PersonaCompactionPolicy `yaml:"compaction,omitempty"`
	Includes    []string                          `yaml:"includes"`
}

// formatDocument writes authored persona fields and instructions as an editor document.
func formatDocument(def daemon.PersonaDefinition) (string, error) {
	frontmatter, err := yaml.Marshal(personaFrontmatter{
		Name: def.Name, Description: def.Description, Model: def.Model, Effort: def.Effort,
		Includes: def.Includes, Compaction: def.Compaction,
	})
	if err != nil {
		return "", fmt.Errorf("could not write persona frontmatter: %w", err)
	}
	body := def.Instructions
	if def.Body != nil {
		body = *def.Body
	}
	if len(frontmatter) > maxPersonaFrontmatterBytes || len(body) > maxDocumentBytes-len(frontmatter)-len("---\n---\n") {
		return "", errors.New("persona document is too large")
	}
	if !utf8.ValidString(body) {
		return "", errors.New("persona document must be UTF-8")
	}
	return "---\n" + string(frontmatter) + "---\n" + body, nil
}

// parseDocument validates an editor document and constructs a write for its workspace.
func parseDocument(text, workspace string) (daemon.PersonaWrite, error) {
	if len(text) > maxDocumentBytes {
		return daemon.PersonaWrite{}, errors.New("persona document is too large")
	}
	if !utf8.ValidString(text) {
		return daemon.PersonaWrite{}, errors.New("persona document must be UTF-8")
	}
	frontmatter, body, err := splitPersonaDocument(text)
	if err != nil {
		return daemon.PersonaWrite{}, err
	}
	fields, err := parsePersonaFrontmatter(frontmatter)
	if err != nil {
		return daemon.PersonaWrite{}, err
	}
	return daemon.PersonaWrite{
		Workspace: workspace, Body: body, Name: fields.Name, Description: fields.Description,
		Model: fields.Model, Effort: fields.Effort, Includes: fields.Includes,
		Compaction: fields.Compaction,
	}, nil
}

func splitPersonaDocument(text string) (string, string, error) {
	first, rest, newline := strings.Cut(text, "\n")
	if !newline || (first != "---" && first != "---\r") {
		return "", "", errors.New("persona document must start with YAML frontmatter (---)")
	}
	frontmatter := rest
	for {
		line, next, newline := strings.Cut(rest, "\n")
		offset := len(frontmatter) - len(rest)
		if offset > maxPersonaFrontmatterBytes {
			return "", "", errors.New("persona frontmatter is too large")
		}
		if line == "---" || (newline && line == "---\r") {
			// The delimiter's newline ends frontmatter. Do not normalize or trim the body.
			return frontmatter[:offset], next, nil
		}
		if !newline {
			return "", "", errors.New("persona document is missing the closing frontmatter delimiter (---)")
		}
		rest = next
	}
}

func parsePersonaFrontmatter(text string) (personaFrontmatter, error) {
	var doc yaml.Node
	dec := yaml.NewDecoder(strings.NewReader(text))
	if err := dec.Decode(&doc); err != nil {
		if errors.Is(err, io.EOF) {
			return personaFrontmatter{}, errors.New("persona frontmatter must be a YAML mapping")
		}
		return personaFrontmatter{}, fmt.Errorf("invalid persona frontmatter: %w", err)
	}
	if len(doc.Content) != 1 || !personaYAMLNode(doc.Content[0], yaml.MappingNode, "!!map") {
		return personaFrontmatter{}, errors.New("persona frontmatter must be a YAML mapping without custom tags or anchors")
	}
	if err := dec.Decode(&yaml.Node{}); !errors.Is(err, io.EOF) {
		return personaFrontmatter{}, errors.New("persona frontmatter must contain exactly one YAML mapping")
	}

	fields := personaFrontmatter{Includes: []string{}}
	seen := map[string]bool{}
	for i := 0; i < len(doc.Content[0].Content); i += 2 {
		key, value := doc.Content[0].Content[i], doc.Content[0].Content[i+1]
		if !personaYAMLNode(key, yaml.ScalarNode, "!!str") {
			return personaFrontmatter{}, errors.New("persona frontmatter keys must be strings")
		}
		if seen[key.Value] {
			return personaFrontmatter{}, fmt.Errorf("duplicate persona frontmatter field %q", key.Value)
		}
		seen[key.Value] = true
		if err := setPersonaFrontmatterField(&fields, key.Value, value); err != nil {
			return personaFrontmatter{}, err
		}
	}
	return fields, nil
}

func personaYAMLNode(node *yaml.Node, kind yaml.Kind, tag string) bool {
	return node.Kind == kind && node.ShortTag() == tag && node.Anchor == ""
}

func setPersonaFrontmatterField(fields *personaFrontmatter, key string, value *yaml.Node) error {
	switch key {
	case "name", "description":
		if !personaYAMLNode(value, yaml.ScalarNode, "!!str") {
			return fmt.Errorf("persona %s must be a string", key)
		}
		if key == "name" {
			fields.Name = value.Value
		} else {
			fields.Description = value.Value
		}
	case "model", "effort":
		text, err := parsePersonaOptionalString(key, value)
		if err != nil {
			return err
		}
		if key == "model" {
			fields.Model = text
		} else {
			fields.Effort = text
		}
	case "compaction":
		return setPersonaCompaction(fields, value)
	case "includes":
		includes, err := parsePersonaIncludes(value)
		if err != nil {
			return err
		}
		fields.Includes = append(fields.Includes, includes...)
	default:
		return fmt.Errorf("unknown persona frontmatter field %q", key)
	}
	return nil
}

func parsePersonaOptionalString(key string, value *yaml.Node) (*string, error) {
	if personaYAMLNode(value, yaml.ScalarNode, "!!str") {
		return new(value.Value), nil
	}
	var text *string
	if !personaYAMLNode(value, yaml.ScalarNode, "!!null") || value.Decode(&text) != nil {
		return nil, fmt.Errorf("persona %s must be a string or null", key)
	}
	return text, nil
}

func setPersonaCompaction(fields *personaFrontmatter, value *yaml.Node) error {
	if personaYAMLNode(value, yaml.ScalarNode, "!!null") {
		var policy *protocol.PersonaCompactionPolicy
		if err := value.Decode(&policy); err != nil || policy != nil {
			return errors.New("persona compaction must be null or a mapping")
		}
		fields.Compaction = nil
		return nil
	}
	policy, err := parsePersonaCompaction(value)
	if err != nil {
		return err
	}
	fields.Compaction = policy
	return nil
}

func parsePersonaIncludes(value *yaml.Node) ([]string, error) {
	if !personaYAMLNode(value, yaml.SequenceNode, "!!seq") {
		return nil, errors.New("persona includes must be a list of paths")
	}
	includes := make([]string, 0, len(value.Content))
	for _, item := range value.Content {
		if !personaYAMLNode(item, yaml.ScalarNode, "!!str") {
			return nil, errors.New("persona include paths must be strings")
		}
		includes = append(includes, item.Value)
	}
	return includes, nil
}

func parsePersonaCompaction(value *yaml.Node) (*protocol.PersonaCompactionPolicy, error) {
	if !personaYAMLNode(value, yaml.MappingNode, "!!map") {
		return nil, errors.New("persona compaction must be a mapping")
	}
	policy := &protocol.PersonaCompactionPolicy{}
	seen := map[string]bool{}
	for i := 0; i < len(value.Content); i += 2 {
		key, item := value.Content[i], value.Content[i+1]
		if !personaYAMLNode(key, yaml.ScalarNode, "!!str") {
			return nil, errors.New("persona compaction keys must be strings")
		}
		if seen[key.Value] {
			return nil, fmt.Errorf("duplicate persona compaction field %q", key.Value)
		}
		seen[key.Value] = true
		if !personaYAMLNode(item, yaml.ScalarNode, "!!str") {
			return nil, fmt.Errorf("persona compaction %s must be a string", key.Value)
		}
		switch key.Value {
		case "mode":
			if item.Value != "augment" && item.Value != "replace_system" {
				return nil, errors.New("persona compaction mode must be augment or replace_system")
			}
			policy.Mode = item.Value
		case "instructions":
			policy.Instructions = item.Value
		default:
			return nil, fmt.Errorf("unknown persona compaction field %q", key.Value)
		}
	}
	if !seen["mode"] || !seen["instructions"] {
		return nil, errors.New("persona compaction requires mode and instructions")
	}
	if strings.TrimSpace(policy.Instructions) == "" {
		return nil, errors.New("persona compaction instructions cannot be blank")
	}
	if len(policy.Instructions) > 32768 {
		return nil, errors.New("persona compaction instructions exceed 32768 UTF-8 bytes")
	}
	return policy, nil
}
