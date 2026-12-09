package daemon

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"albedo/cli/internal/daemon/protocol"
)

// Binding keys are canonical JSON pointers. Reject ancestor assignments before
// resolving optional values so omission cannot make an ambiguous form valid.
func validateBodyBindings(bindings map[string]protocol.Binding) error {
	for pointer := range bindings {
		if err := validateBodyBindingPointer(pointer, bindings); err != nil {
			return err
		}
	}
	return nil
}

func validateBodyBindingPointer(pointer string, bindings map[string]protocol.Binding) error {
	if !strings.HasPrefix(pointer, "/") {
		return errors.New("body binding keys must be JSON pointers")
	}
	for i := 0; i < len(pointer); i++ {
		switch pointer[i] {
		case '~':
			if i+1 == len(pointer) || pointer[i+1] != '0' && pointer[i+1] != '1' {
				return fmt.Errorf("invalid JSON pointer escape in %q", pointer)
			}
			i++
		case '/':
			if i > 0 {
				if _, exists := bindings[pointer[:i]]; exists {
					return errors.New("overlapping body bindings")
				}
			}
		}
	}
	return nil
}

func bindingText(raw json.RawMessage) (string, error) {
	var text string
	if json.Unmarshal(raw, &text) == nil {
		return text, nil
	}
	var scalar any
	if json.Unmarshal(raw, &scalar) != nil {
		return "", errors.New("invalid binding value")
	}
	switch scalar.(type) {
	case bool, float64:
		return string(raw), nil
	}
	return "", errors.New("path, query, and header bindings require scalar values")
}

func resolveBinding(raw, row, form, session json.RawMessage) (json.RawMessage, error) {
	var binding struct {
		Source  string          `json:"source"`
		Value   json.RawMessage `json:"value"`
		Pointer string          `json:"pointer"`
	}
	if err := json.Unmarshal(raw, &binding); err != nil {
		return nil, err
	}
	if binding.Source == "literal" {
		if binding.Value == nil {
			return nil, errors.New("literal binding requires a value")
		}
		return binding.Value, nil
	}
	target, err := selectBindingTarget(binding.Source, row, form, session)
	if err != nil {
		return nil, err
	}
	if binding.Pointer == "" {
		return target, nil
	}
	return resolveBindingPointer(target, binding.Pointer, binding.Source)
}

func selectBindingTarget(source string, row, form, session json.RawMessage) (json.RawMessage, error) {
	var target json.RawMessage
	switch source {
	case "row":
		target = row
	case "form":
		target = form
	case "session":
		target = session
	default:
		return nil, errors.New("unknown binding source")
	}
	if target == nil {
		return nil, errors.New("action requires its displayed row or session")
	}
	return target, nil
}

func resolveBindingPointer(raw json.RawMessage, pointer, source string) (json.RawMessage, error) {
	if !strings.HasPrefix(pointer, "/") {
		return nil, errors.New("invalid JSON pointer")
	}
	current := raw
	for token := range strings.SplitSeq(pointer[1:], "/") {
		unescaped := strings.ReplaceAll(strings.ReplaceAll(token, "~1", "/"), "~0", "~")
		var err error
		current, err = stepBindingPointer(current, unescaped, source)
		if err != nil {
			return nil, err
		}
	}
	return current, nil
}

func stepBindingPointer(raw json.RawMessage, token, source string) (json.RawMessage, error) {
	if len(raw) > 0 && raw[0] == '[' {
		return stepArrayBindingPointer(raw, token)
	}
	return stepObjectBindingPointer(raw, token, source)
}

func stepArrayBindingPointer(raw json.RawMessage, token string) (json.RawMessage, error) {
	var array []json.RawMessage
	if err := json.Unmarshal(raw, &array); err != nil {
		return nil, err
	}
	index, err := strconv.Atoi(token)
	if err != nil || index < 0 || index >= len(array) {
		return nil, errors.New("binding array index is missing")
	}
	return array[index], nil
}

func stepObjectBindingPointer(raw json.RawMessage, token, source string) (json.RawMessage, error) {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err != nil {
		return nil, errors.New("binding pointer does not name an object field")
	}
	value, exists := object[token]
	if !exists {
		if source == "form" {
			return nil, &missingFormBindingError{Field: token}
		}
		return nil, fmt.Errorf("binding field %q is missing", token)
	}
	return value, nil
}

func setBodyPointer(root map[string]any, pointer string, value any) error {
	if !strings.HasPrefix(pointer, "/") {
		return errors.New("body binding keys must be JSON pointers")
	}
	tokens := strings.Split(pointer[1:], "/")
	current := root
	for i, token := range tokens {
		token = strings.ReplaceAll(strings.ReplaceAll(token, "~1", "/"), "~0", "~")
		if i == len(tokens)-1 {
			current[token] = value
			return nil
		}
		child, ok := current[token].(map[string]any)
		if !ok {
			if _, exists := current[token]; exists {
				return errors.New("overlapping body bindings")
			}
			child = map[string]any{}
			current[token] = child
		}
		current = child
	}
	return nil
}

type missingFormBindingError struct{ Field string }

func (e *missingFormBindingError) Error() string { return "form field " + e.Field + " is omitted" }
