// Package gleamgen generates Gleam wire types, JSON codecs, and optional
// qcheck value generators from an OpenAPI 3.x document.
//
// It has no project-specific paths, package names, or pattern assumptions;
// callers configure package names, output directories, header metadata, and
// any schema regex samples via Config.
//
// The generated modules call a hand-written runtime module named after each
// package: Config.WirePackage holds the Patch type, the object builders and
// the bounded decoders, and Config.ValuesPackage holds the bounded qcheck
// generators and the Case type. Albedo's albedo_wire package is the reference
// wire runtime.
//
// Beyond OpenAPI itself, the generator reads two conventions: a schema whose
// name ends in Patch is a merge-patch body, like one a PATCH operation takes,
// and the x-min-utf8-bytes and x-max-utf8-bytes keywords bound a string's
// UTF-8 length.
package gleamgen

import (
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sort"
)

// casesModule is the value generator module that lists every schema's case.
const casesModule = "cases"

// CodecMode selects which JSON codecs are generated for each schema.
type CodecMode int

const (
	// CodecBoth emits both encoders and decoders for every schema (default).
	CodecBoth CodecMode = iota
	// CodecServer emits encoders for schemas reachable from operation
	// responses and decoders for schemas reachable from operation request
	// bodies and parameters. Schemas reachable from both (or from neither,
	// when OmitUnreferenced is false) receive both codecs.
	CodecServer
	// CodecClient emits encoders for schemas reachable from operation request
	// bodies and parameters and decoders for schemas reachable from operation
	// responses. Schemas reachable from both (or from neither, when
	// OmitUnreferenced is false) receive both codecs.
	CodecClient
)

// Config parameterizes Gleam code generation for any OpenAPI document.
type Config struct {
	// WirePackage is the Gleam package and runtime module name for generated
	// types, encoders, and decoders (required, e.g. "my_api_wire").
	WirePackage string
	// WireDir is the directory receiving generated codec modules
	// (<WireDir>/<module>.gleam). Required.
	WireDir string
	// Mode selects whether to emit encoders, decoders, or both for each
	// schema (defaults to CodecBoth).
	Mode CodecMode
	// OmitUnreferenced skips component schemas that no operation reaches.
	OmitUnreferenced bool
	// ValuesPackage is the optional Gleam package name for generated qcheck
	// value generators. When empty (or ValuesDir is empty), no generator
	// modules are emitted.
	ValuesPackage string
	// ValuesDir is the optional directory receiving generated qcheck modules.
	ValuesDir string
	// SourceLabel names the OpenAPI file in generated module headers
	// (defaults to "openapi.yaml").
	SourceLabel string
	// ToolLabel names the generating command in module headers
	// (defaults to "gleamgen").
	ToolLabel string
	// DocsHint is an optional extra doc line placed in codec module headers.
	DocsHint string
	// PatternSamples supplies valid sample strings for schema regex `pattern`
	// constraints when generating qcheck value generators.
	PatternSamples map[string][]string
	// FormatSamples overrides or extends DefaultFormatSamples for OpenAPI
	// `format` annotations when generating qcheck value generators.
	FormatSamples map[string][]string
	// SkipFormat disables running `gleam format --stdin` on generated sources.
	SkipFormat bool
}

// Output is one generated Gleam file.
type Output struct {
	Path    string
	Content string
}

// DefaultFormatSamples returns realistic sample strings for common OpenAPI
// string formats.
func DefaultFormatSamples() map[string][]string {
	return map[string][]string{
		"date-time": {"2026-10-02T14:00:00Z"},
		"date":      {"2026-10-02"},
		"email":     {"user@example.com"},
		"uri":       {"https://example.com/v1", "http://127.0.0.1:8080"},
		"uuid":      {"01a0fcea-2b00-7000-8000-000000000001"},
	}
}

func (c Config) normalized() (Config, error) {
	if c.WirePackage == "" {
		return Config{}, errors.New("gleamgen: WirePackage is required")
	}
	if c.WireDir == "" {
		return Config{}, errors.New("gleamgen: WireDir is required")
	}
	switch c.Mode {
	case CodecBoth, CodecServer, CodecClient:
	default:
		return Config{}, fmt.Errorf("gleamgen: unknown CodecMode %d", c.Mode)
	}
	if c.emitValues() && c.Mode != CodecBoth {
		return Config{}, errors.New("gleamgen: ValuesPackage requires CodecBoth so generated cases can round-trip every schema")
	}
	if c.SourceLabel == "" {
		c.SourceLabel = "openapi.yaml"
	}
	if c.ToolLabel == "" {
		c.ToolLabel = "gleamgen"
	}
	formats := DefaultFormatSamples()
	maps.Copy(formats, c.FormatSamples)
	c.FormatSamples = formats
	return c, nil
}

func (c Config) emitValues() bool {
	return c.ValuesPackage != "" && c.ValuesDir != ""
}

// Generate reads an OpenAPI YAML/JSON document and returns the generated Gleam
// modules along with the output directories that own them.
func Generate(data []byte, cfg Config) ([]Output, []string, error) {
	cfg, err := cfg.normalized()
	if err != nil {
		return nil, nil, err
	}
	model, err := newGleamModel(data, cfg)
	if err != nil {
		return nil, nil, err
	}
	sources := map[string]string{}
	dirs := []string{cfg.WireDir}
	for _, module := range model.moduleList {
		content, err := model.codecModule(module)
		if err != nil {
			return nil, nil, err
		}
		sources[filepath.Join(cfg.WireDir, module+".gleam")] = content
	}
	if cfg.emitValues() {
		if slices.Contains(model.moduleList, casesModule) {
			return nil, nil, fmt.Errorf("gleamgen: an operation tag makes a module named %s, which the value generators use for their cases", casesModule)
		}
		dirs = append(dirs, cfg.ValuesDir)
		for _, module := range model.moduleList {
			content, err := model.valuesModule(module)
			if err != nil {
				return nil, nil, err
			}
			sources[filepath.Join(cfg.ValuesDir, module+".gleam")] = content
		}
		sources[filepath.Join(cfg.ValuesDir, casesModule+".gleam")] = model.casesModule()
	}
	paths := make([]string, 0, len(sources))
	for path := range sources {
		paths = append(paths, path)
	}
	sort.Strings(paths)
	outputs := make([]Output, 0, len(paths))
	for _, path := range paths {
		content := sources[path]
		if !cfg.SkipFormat {
			formatted, err := formatGleam(content)
			if err != nil {
				return nil, nil, fmt.Errorf("format %s: %w", path, err)
			}
			content = formatted
		}
		outputs = append(outputs, Output{Path: path, Content: content})
	}
	return outputs, dirs, nil
}

// Prune removes, or in check mode reports, generated Gleam files in dirs that
// are no longer part of outputs.
func Prune(dirs []string, outputs []Output, check bool) error {
	wanted := map[string]bool{}
	for _, output := range outputs {
		wanted[filepath.Clean(output.Path)] = true
	}
	for _, dir := range dirs {
		if err := os.MkdirAll(dir, 0o755); err != nil { //nolint:gosec // G301: generated source directories are checked into git
			return err
		}
		matches, err := filepath.Glob(filepath.Join(dir, "*.gleam"))
		if err != nil {
			return err
		}
		for _, path := range matches {
			if wanted[filepath.Clean(path)] {
				continue
			}
			if check {
				return fmt.Errorf("generated API is stale: %s is no longer generated", path)
			}
			if err := os.Remove(path); err != nil {
				return err
			}
		}
	}
	return nil
}
