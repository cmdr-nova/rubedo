package daemon

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

func value[T any](pointer *T) T {
	if pointer != nil {
		return *pointer
	}
	var zero T
	return zero
}

func timestampMilliseconds(value string) *int64 {
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return nil
	}
	ms := parsed.UnixMilli()
	return &ms
}

func timestampSeconds(value string) *int64 {
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return nil
	}
	seconds := parsed.Unix()
	return &seconds
}

func intPointer(value *int64) *int {
	if value == nil {
		return nil
	}
	n := int(*value)
	return &n
}

func requireObservedETag(etag string) error {
	if etag == "" {
		return errors.New("this change requires the resource's observed ETag; refresh it first")
	}
	return nil
}

func observedHeaders(etag string) (http.Header, error) {
	if err := requireObservedETag(etag); err != nil {
		return nil, err
	}
	return http.Header{"If-Match": {etag}, "Content-Type": {"application/merge-patch+json"}}, nil
}

func decodeRequired(data []byte, target any, names ...string) error {
	data = bytes.TrimSpace(data)
	if len(data) == 0 || data[0] != '{' {
		return fieldError("object")
	}
	kind := reflect.TypeOf(target).Elem()
	generated := kind.PkgPath() == reflect.TypeFor[protocol.Session]().PkgPath()
	if generated || len(names) > 0 {
		var tree any
		decoder := json.NewDecoder(bytes.NewReader(data))
		decoder.UseNumber()
		if err := decoder.Decode(&tree); err != nil {
			return err
		}
		fields, ok := tree.(map[string]any)
		if !ok {
			return fieldError("object")
		}
		for _, name := range names {
			if _, ok := fields[name]; !ok {
				return fieldError(name)
			}
		}
		if generated {
			if err := validateWireValue(tree, kind); err != nil {
				return err
			}
		}
	}
	return json.Unmarshal(data, target)
}

// Validate one parsed tree so nested required members and nulls never become
// Go zero values. Raw unions are decoded by their discriminated adapters.
func validateWireValue(value any, kind reflect.Type) error {
	if kind == reflect.TypeFor[json.RawMessage]() {
		return nil
	}
	if kind.Kind() == reflect.Pointer {
		if value == nil {
			return nil
		}
		return validateWireValue(value, kind.Elem())
	}
	if value == nil {
		return fieldError("null " + kind.String())
	}
	if kind.Kind() == reflect.Struct {
		return validateWireStruct(value, kind)
	}
	if kind.Kind() == reflect.Slice {
		return validateWireSlice(value, kind.Elem())
	}
	if kind.Kind() == reflect.Map {
		return validateWireMap(value, kind.Elem())
	}
	return nil
}

func validateWireStruct(value any, kind reflect.Type) error {
	fields, ok := value.(map[string]any)
	if !ok {
		return fieldError("object")
	}
	for field := range kind.Fields() {
		if err := validateWireStructField(field, fields); err != nil {
			return err
		}
	}
	return nil
}

func validateWireStructField(field reflect.StructField, fields map[string]any) error {
	name, options, _ := strings.Cut(field.Tag.Get("json"), ",")
	if name == "" || name == "-" {
		return nil
	}
	child, present := fields[name]
	if !present {
		if !strings.Contains(options, "omitempty") {
			return fieldError(name)
		}
		return nil
	}
	if child == nil && field.Type != reflect.TypeFor[json.RawMessage]() {
		if field.Tag.Get("nullable") != "true" {
			return fieldError(name)
		}
		return nil
	}
	if err := validateWireValue(child, field.Type); err != nil {
		return fmtField(name, err)
	}
	return nil
}

func validateWireSlice(value any, elemType reflect.Type) error {
	items, ok := value.([]any)
	if !ok {
		return fieldError("array")
	}
	for _, item := range items {
		if err := validateWireValue(item, elemType); err != nil {
			return err
		}
	}
	return nil
}

func validateWireMap(value any, elemType reflect.Type) error {
	fields, ok := value.(map[string]any)
	if !ok {
		return fieldError("object")
	}
	for _, child := range fields {
		if err := validateWireValue(child, elemType); err != nil {
			return err
		}
	}
	return nil
}
func fmtField(name string, err error) error { return errors.New(name + ": " + err.Error()) }

// optionalText omits unset optional request fields.
func optionalText(text string) *string {
	if text == "" {
		return nil
	}
	return &text
}
