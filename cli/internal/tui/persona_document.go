package tui

import (
	"errors"
	"fmt"
	"io"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
	"go.yaml.in/yaml/v3"
)

// Allow a full 1 MiB authored body and a separate budget for YAML-escaped
// metadata and include paths. A catalog draft is not a file-import payload.
const maxPersonaFrontmatterBytes = 1 << 20
const maxPersonaDocumentBytes = (1 << 20) + maxPersonaFrontmatterBytes + 10 // Two CRLF delimiter lines.

type personaFrontmatter struct {
	Name        string   `yaml:"name"`
	Description string   `yaml:"description"`
	Model       *string  `yaml:"model"`
	Effort      *string  `yaml:"effort"`
	Includes    []string `yaml:"includes"`
}

func personaDocument(def daemon.PersonaDefinition) (string, error) {
	frontmatter, err := yaml.Marshal(personaFrontmatter{
		Name: def.Name, Description: def.Description, Model: def.Model, Effort: def.Effort, Includes: def.Includes,
	})
	if err != nil {
		return "", fmt.Errorf("could not write persona frontmatter: %w", err)
	}
	body := def.Instructions
	if def.Body != nil {
		body = *def.Body
	}
	if len(frontmatter) > maxPersonaFrontmatterBytes || len(body) > maxPersonaDocumentBytes-len(frontmatter)-len("---\n---\n") {
		return "", errors.New("persona document is too large")
	}
	if !utf8.ValidString(body) {
		return "", errors.New("persona document must be UTF-8")
	}
	return "---\n" + string(frontmatter) + "---\n" + body, nil
}

func parsePersonaDocument(text, workspace string) (daemon.PersonaWrite, error) {
	if len(text) > maxPersonaDocumentBytes {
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
		var text *string
		if personaYAMLNode(value, yaml.ScalarNode, "!!str") {
			text = new(value.Value)
		} else if !personaYAMLNode(value, yaml.ScalarNode, "!!null") || value.Decode(&text) != nil {
			return fmt.Errorf("persona %s must be a string or null", key)
		}
		if key == "model" {
			fields.Model = text
		} else {
			fields.Effort = text
		}
	case "includes":
		if !personaYAMLNode(value, yaml.SequenceNode, "!!seq") {
			return errors.New("persona includes must be a list of paths")
		}
		for _, item := range value.Content {
			if !personaYAMLNode(item, yaml.ScalarNode, "!!str") {
				return errors.New("persona include paths must be strings")
			}
			fields.Includes = append(fields.Includes, item.Value)
		}
	default:
		return fmt.Errorf("unknown persona frontmatter field %q", key)
	}
	return nil
}
