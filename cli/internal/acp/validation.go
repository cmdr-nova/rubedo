package acp

import (
	"encoding/json"
	"errors"
	"net/url"
	"path/filepath"
	"strings"
)

const (
	compactCommand = "compact"
	compactPrompt  = "/" + compactCommand
)

func fullSessionID(id string) bool {
	if len(id) != 36 {
		return false
	}
	for i, c := range id {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
		} else if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

func isCompactPrompt(blocks []json.RawMessage) bool {
	text, ok := soleText(blocks)
	return ok && text == compactPrompt
}

// soleText is the text of blocks when they are one text block.
func soleText(blocks []json.RawMessage) (string, bool) {
	if len(blocks) != 1 {
		return "", false
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(blocks[0], &fields) != nil {
		return "", false
	}
	var kind, text string
	if json.Unmarshal(fields["type"], &kind) != nil || kind != blockText {
		return "", false
	}
	if json.Unmarshal(fields["text"], &text) != nil {
		return "", false
	}
	return text, true
}

const (
	blockText         = "text"
	blockResourceLink = "resource_link"
	blockImage        = "image"
	blockResource     = "resource"
)

type blockSpec struct {
	required []string
	text     []string
	object   []string
	local    bool
	sized    bool
}

var promptBlocks = map[string]blockSpec{
	blockImage: {
		required: []string{"mimeType", "data"},
		text:     []string{"uri"},
		object:   []string{"_meta", "annotations"},
	},
	blockResource: {
		object: []string{"_meta", "annotations"},
	},
	blockText: {
		required: []string{"text"},
		object:   []string{"_meta", "annotations"},
	},
	blockResourceLink: {
		required: []string{"uri", "name"},
		text:     []string{"mimeType", "description", "title"},
		object:   []string{"_meta", "annotations"},
		local:    true,
		sized:    true,
	},
}

var daemonNames = map[string]string{"_meta": "meta", "mimeType": "mime_type"}

func translatePrompt(raw []json.RawMessage) ([]json.RawMessage, error) {
	if raw == nil {
		return nil, errors.New("prompt must be an array")
	}
	blocks := make([]json.RawMessage, 0, len(raw))
	for _, block := range raw {
		fields, err := decodeBlock(block)
		if err != nil {
			return nil, err
		}
		encoded, err := json.Marshal(fields)
		if err != nil {
			return nil, err
		}
		blocks = append(blocks, encoded)
	}
	return blocks, nil
}

func decodeBlock(block json.RawMessage) (map[string]json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(block, &fields) != nil || fields == nil {
		return nil, errors.New("invalid content block")
	}
	var kind string
	_ = json.Unmarshal(fields["type"], &kind)
	spec, accepted := promptBlocks[kind]
	if !accepted {
		return nil, errors.New("unsupported prompt block")
	}
	if err := validateBlockFields(fields, spec); err != nil {
		return nil, err
	}
	if err := validateBlockExtras(kind, fields, spec); err != nil {
		return nil, err
	}
	renameDaemonFields(fields)
	return fields, nil
}

func validateBlockFields(fields map[string]json.RawMessage, spec blockSpec) error {
	for _, key := range spec.required {
		if err := requireString(fields, key); err != nil {
			return err
		}
	}
	for _, key := range spec.text {
		if err := optionalString(fields, key); err != nil {
			return err
		}
	}
	for _, key := range spec.object {
		if err := optionalObject(fields, key); err != nil {
			return err
		}
	}
	return nil
}

func validateBlockExtras(kind string, fields map[string]json.RawMessage, spec blockSpec) error {
	if spec.sized {
		if err := validateResourceSize(fields); err != nil {
			return err
		}
	}
	if spec.local {
		var uri string
		_ = json.Unmarshal(fields["uri"], &uri)
		if _, _, err := resourcePath(uri); err != nil {
			return err
		}
	}
	if kind == blockResource {
		resource, err := translateResource(fields["resource"])
		if err != nil {
			return err
		}
		fields["resource"] = resource
	}
	return nil
}

func validateResourceSize(fields map[string]json.RawMessage) error {
	value, exists := fields["size"]
	if !exists || string(value) == "null" {
		return nil
	}
	var size int64
	if json.Unmarshal(value, &size) != nil || size < 0 {
		return errors.New("invalid resource size")
	}
	return nil
}

func translateResource(raw json.RawMessage) (json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		return nil, errors.New("resource must be an object")
	}
	if err := requireString(fields, "uri"); err != nil {
		return nil, err
	}
	_, hasText := fields["text"]
	_, hasBlob := fields["blob"]
	if hasText == hasBlob {
		return nil, errors.New("resource requires exactly one of text or blob")
	}
	payload := "text"
	if hasBlob {
		payload = "blob"
	}
	if err := requireString(fields, payload); err != nil {
		return nil, err
	}
	if err := optionalString(fields, "mimeType"); err != nil {
		return nil, err
	}
	if err := optionalObject(fields, "_meta"); err != nil {
		return nil, err
	}
	renameDaemonFields(fields)
	return json.Marshal(fields)
}

func renameDaemonFields(fields map[string]json.RawMessage) {
	for from, to := range daemonNames {
		if value, exists := fields[from]; exists {
			fields[to] = value
			delete(fields, from)
		}
	}
}

func requireString(fields map[string]json.RawMessage, key string) error {
	var value string
	if json.Unmarshal(fields[key], &value) != nil || string(fields[key]) == "null" {
		return errors.New("missing block " + key)
	}
	return nil
}

func optionalString(fields map[string]json.RawMessage, key string) error {
	value, exists := fields[key]
	if !exists || string(value) == "null" {
		return nil
	}
	var text string
	if json.Unmarshal(value, &text) != nil {
		return errors.New("invalid block " + key)
	}
	return nil
}

func optionalObject(fields map[string]json.RawMessage, key string) error {
	value, exists := fields[key]
	if !exists || string(value) == "null" {
		return nil
	}
	var object map[string]json.RawMessage
	if json.Unmarshal(value, &object) != nil || object == nil {
		return errors.New("invalid block " + key)
	}
	return nil
}

func resourcePath(uri string) (string, bool, error) {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Scheme == "" || strings.ContainsRune(uri, 0) {
		return "", false, errors.New("invalid resource URI")
	}
	if !strings.EqualFold(parsed.Scheme, "file") {
		return "", false, nil
	}
	if parsed.Opaque != "" || parsed.User != nil || (parsed.Host != "" && parsed.Host != "localhost") || parsed.RawQuery != "" || parsed.ForceQuery || strings.Contains(uri, "#") || strings.Contains(uri, "?") || !filepath.IsAbs(parsed.Path) || strings.ContainsRune(parsed.Path, 0) {
		return "", false, errors.New("file URI must identify an absolute local path")
	}
	return parsed.Path, true, nil
}
