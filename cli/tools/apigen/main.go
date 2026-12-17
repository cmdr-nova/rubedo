// apigen derives Go wire types and HTTP requests from the daemon contract.
package main

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"

	"albedo/apigen/gleamgen"

	"github.com/getkin/kin-openapi/openapi3"
	"github.com/oapi-codegen/oapi-codegen/v2/pkg/codegen"
	"go.yaml.in/yaml/v3"
)

//go:embed requests.tmpl
var requestsTemplate string

func main() {
	check := flag.Bool("check", false, "fail if generated code differs")
	flag.Parse()
	if err := generate(*check); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

type generatedOutput struct {
	path    string
	content string
}

const oapiCodegenVersion = "v2.9.0"

func generate(check bool) error {
	const root = "../../.."
	data, err := os.ReadFile(root + "/docs/openapi.yaml")
	if err != nil {
		return err
	}
	var document map[string]any
	if err = yaml.Unmarshal(data, &document); err != nil {
		return err
	}
	digest, err := contractDigest(data)
	if err != nil {
		return err
	}
	sections := buildSectionIndex(document)
	spec, excluded, err := loadProjectedSpec(document)
	if err != nil {
		return err
	}
	source, patches, patchParents, err := generateProtocolCode(spec, excluded)
	if err != nil {
		return err
	}
	outputs, err := buildGeneratedOutputs(root, digest, source, patches, sections.withPatchParents(patchParents), document)
	if err != nil {
		return err
	}
	protocolDir := filepath.Join(root, "cli", "internal", "daemon", "protocol")
	if err = pruneProtocolFiles(protocolDir, outputs, check); err != nil {
		return err
	}
	gleam, generatedDirs, err := generateGleamCode(root, data)
	if err != nil {
		return err
	}
	if err = gleamgen.Prune(generatedDirs, gleam, check); err != nil {
		return err
	}
	for _, out := range gleam {
		outputs = append(outputs, generatedOutput{path: out.Path, content: out.Content})
	}
	return writeOrCheckOutputs(outputs, check)
}

func generateGleamCode(root string, data []byte) ([]gleamgen.Output, []string, error) {
	return gleamgen.Generate(data, gleamgen.Config{
		WirePackage:      "albedo_wire",
		WireDir:          filepath.Join(root, "packages", "albedo_wire", "src", "albedo_wire"),
		Mode:             gleamgen.CodecServer,
		OmitUnreferenced: true,
		SourceLabel:      "docs/openapi.yaml",
		ToolLabel:        "cli/tools/apigen",
		DocsHint:         "packages/albedo_wire/README.md states how schemas map to Gleam.",
	})
}

func loadProjectedSpec(document map[string]any) (*openapi3.T, []string, error) {
	// oapi-codegen supports 3.1. Streamed item schemas stay in the canonical
	// 3.2 document; the adapter owns framing, delivery and cursor recovery.
	document["openapi"] = "3.1.0"
	components := mustMap(document["components"], "components")
	schemas := mustMap(components["schemas"], "components.schemas")
	for name, schema := range schemas {
		project(schema)
		if name == "DynamicJSON" {
			mustMap(schema, "schema "+name)["x-go-type"] = "json.RawMessage"
		}
	}
	projectParameters(document["paths"])
	projectParameters(components["parameters"])
	excluded := withoutGoClient(mustMap(document["paths"], "paths"))
	data, err := json.Marshal(document)
	if err != nil {
		return nil, nil, err
	}
	spec, err := openapi3.NewLoader().LoadFromData(data)
	if err != nil {
		return nil, nil, err
	}
	return spec, excluded, nil
}

func generateProtocolCode(spec *openapi3.T, excluded []string) (string, string, map[string]string, error) {
	version := oapiCodegenVersion
	source, err := codegen.Generate(spec, codegen.Configuration{
		PackageName:   "protocol",
		Generate:      codegen.GenerateOptions{Models: true, Client: true},
		Compatibility: codegen.CompatibilityOptions{DisableRequiredReadOnlyAsPointer: true},
		OutputOptions: codegen.OutputOptions{
			SkipPrune:             true,
			SkipEnumValidate:      true,
			ExcludeOperationIDs:   excluded,
			NameNormalizer:        "ToCamelCaseWithInitialisms",
			AdditionalInitialisms: []string{"UTF8", "TTL", "MCP", "HTTP", "JJ"},
			// oapi-codegen v2.9.0 stopped emitting omitempty on optional nullable
			// fields; preserve omitempty so unset optional pointers stay absent
			// and patchTypes keeps wrapping optional nullable fields in
			// NullablePatchField.
			StructTags: codegen.StructTagsConfig{
				Tags: []codegen.StructTagTemplate{
					{Name: "json", Template: `{{.FieldName}}{{if .OmitZero}},omitzero{{else if or .OmitEmpty .IsOptional}},omitempty{{end}}`},
				},
			},
			UserTemplates: map[string]string{
				"client.tmpl":                requestsTemplate,
				"client-with-responses.tmpl": "// Response decoding is owned by the daemon adapter.\n",
			},
		},
		NoVCSVersionOverride: &version,
	})
	if err != nil {
		return "", "", nil, err
	}
	return patchTypes(source)
}

func buildGeneratedOutputs(root, digest, source, patches string, sections sectionIndex, document map[string]any) ([]generatedOutput, error) {
	protocolDir := filepath.Join(root, "cli", "internal", "daemon", "protocol")
	splitOutputs, err := splitProtocolSource(protocolDir, source, oapiCodegenVersion, sections)
	if err != nil {
		return nil, err
	}
	outputs := make([]generatedOutput, 0, len(splitOutputs)+8)
	outputs = append(outputs, splitOutputs...)
	outputs = append(outputs,
		generatedOutput{filepath.Join(protocolDir, "patches.gen.go"), patches},
		generatedOutput{filepath.Join(protocolDir, "digest.gen.go"), "// Code generated by apigen. DO NOT EDIT.\n\npackage protocol\n\n// APIDigest identifies the wire contract these types were generated from.\n// The daemon reports its own in GET /server; a different value means this\n// client's decoders may reject what the daemon sends.\nconst APIDigest = \"" + digest + "\"\n"},
		generatedOutput{filepath.Join(root, "apps", "albedo", "src", "albedo", "http", "api_digest.gleam"), "//// Generated by cli/tools/apigen from docs/openapi.yaml. Do not edit.\n//// GET /server reports it so a client built from another contract can tell.\n\npub const digest =\n  \"" + digest + "\"\n"},
		generatedOutput{filepath.Join(root, "web", "src", "lib", "api-digest.gen.ts"), "// Generated by cli/tools/apigen from docs/openapi.yaml. Do not edit.\n// A paired page compares it with the api_digest GET /server reports.\n\nexport const apiDigest =\n  '" + digest + "';\n"},
	)
	metadata, err := contractMetadata(document)
	if err != nil {
		return nil, err
	}
	for path, content := range metadata {
		outputs = append(outputs, generatedOutput{filepath.Join(root, path), content})
	}
	return outputs, nil
}

func writeOrCheckOutputs(outputs []generatedOutput, check bool) error {
	for _, output := range outputs {
		if check {
			current, err := os.ReadFile(output.path)
			if err != nil {
				return err
			}
			if !bytes.Equal(current, []byte(output.content)) {
				return fmt.Errorf("generated API is stale (%s); run go generate ./internal/daemon", output.path)
			}
			continue
		}
		if err := os.WriteFile(output.path, []byte(output.content), 0o644); err != nil { //nolint:gosec // G306: generated source files are checked into git and must be readable
			return err
		}
	}
	return nil
}

// withoutGoClient lists the operations marked x-albedo-go-client: false. The
// Go client never calls them; the companion or the web client does. They stay
// in the digest, the reference pages and the recovery table.
func withoutGoClient(paths map[string]any) []string {
	var ids []string
	for path, item := range paths {
		for _, op := range mustMap(item, "path "+path) {
			opMap, ok := op.(map[string]any)
			if !ok {
				continue
			}
			if include, ok := opMap["x-albedo-go-client"].(bool); ok && !include {
				ids = append(ids, mustString(opMap["operationId"], "operationId"))
			}
		}
	}
	return ids
}

// contractDigest hashes the contract as authored, without the prose and
// examples, so rewording a description does not split clients from daemons
// while any change to a shape, a required set or a route does. The Go client
// selection is not wire contract either.
func contractDigest(data []byte) (string, error) {
	var document any
	if err := yaml.Unmarshal(data, &document); err != nil {
		return "", err
	}
	canonical, err := json.Marshal(withoutProse(document, false))
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return hex.EncodeToString(sum[:]), nil
}

// withoutProse drops documentation keywords. Inside a properties map the keys
// are field names, so a field called description stays.
func withoutProse(value any, names bool) any {
	switch node := value.(type) {
	case []any:
		result := make([]any, len(node))
		for index, child := range node {
			result[index] = withoutProse(child, false)
		}
		return result
	case map[string]any:
		result := make(map[string]any, len(node))
		for key, child := range node {
			if !names && (key == "description" || key == "summary" || key == "example" || key == "examples" || key == "x-albedo-go-client") {
				continue
			}
			result[key] = withoutProse(child, !names && key == "properties")
		}
		return result
	}
	return value
}

// project selects Go representations without changing the wire contract.
// Unions remain raw JSON for the adapter's discriminated decoding. Scalars
// keep their wire values; timestamps are parsed by the application adapter.
func project(value any) {
	switch node := value.(type) {
	case []any:
		for _, child := range node {
			project(child)
		}
	case map[string]any:
		projectChildren(node)
		projectProperties(node)
		projectItemsAndConst(node)
		kind, nullable := projectType(node)
		kind, nullable = projectUnions(node, kind, nullable)
		projectScalar(node, kind)
		finalizeProjection(node, kind, nullable)
	}
}

func projectChildren(node map[string]any) {
	for _, key := range []string{"properties", "$defs", "items", "prefixItems", "anyOf", "oneOf", "allOf", "additionalProperties"} {
		child := node[key]
		if key == "properties" || key == "$defs" {
			if members, ok := child.(map[string]any); ok {
				for _, member := range members {
					project(member)
				}
			}
		} else {
			project(child)
		}
	}
}

func projectProperties(node map[string]any) {
	properties, ok := node["properties"].(map[string]any)
	if !ok {
		return
	}
	for name, child := range properties {
		property := mustMap(child, "property "+name)
		if name == "etag" {
			property["x-go-name"] = "ETag"
		}
		if baseName, hasIDsSuffix := strings.CutSuffix(name, "_ids"); hasIDsSuffix {
			property["x-go-name"] = codegen.ToCamelCaseWithInitialisms(baseName) + "IDs"
		}
		kind, _ := property["type"].(string)
		if kind == "array" || property["x-go-type"] == "json.RawMessage" || (kind == "object" && property["properties"] == nil) {
			property["x-go-type-skip-optional-pointer"] = true
		}
	}
}

func projectItemsAndConst(node map[string]any) {
	if items, ok := node["items"].(bool); ok && !items {
		// Object-form false schema keeps the tuple restriction while
		// avoiding the loader's unsupported boolean items schema.
		node["items"] = map[string]any{"not": map[string]any{}}
	}
	if constant, ok := node["const"]; ok {
		switch constant.(type) {
		case string:
			node["type"] = "string"
		case int, int64:
			node["type"] = "integer"
		case bool:
			node["type"] = "boolean"
		}
	}
}

func projectType(node map[string]any) (string, bool) {
	kind, _ := node["type"].(string)
	nullable := kind == "null"
	kinds, ok := node["type"].([]any)
	if !ok {
		return kind, nullable
	}
	for _, member := range kinds {
		if member == "null" {
			nullable = true
		}
	}
	if len(kinds) == 2 && nullable {
		for _, member := range kinds {
			if member != "null" {
				kind = mustString(member, "type")
			}
		}
	} else {
		node["x-go-type"] = "json.RawMessage"
	}
	return kind, nullable
}

func projectUnions(node map[string]any, kind string, nullable bool) (string, bool) {
	for _, keyword := range []string{"anyOf", "oneOf"} {
		members, ok := node[keyword].([]any)
		if !ok {
			continue
		}
		var nonnull []map[string]any
		for _, member := range members {
			branch := mustMap(member, keyword)
			if branch["type"] == "null" {
				nullable = true
			} else {
				nonnull = append(nonnull, branch)
			}
		}
		switch {
		case len(nonnull) == 1 && nullable && nonnull[0]["type"] == "array":
			// Inline nullable arrays otherwise lose their array shape in
			// oapi-codegen's single-branch union handling.
			maps.Copy(node, nonnull[0])
			node["type"] = []any{"array", "null"}
			delete(node, keyword)
			kind = "array"
		case node["properties"] != nil:
			delete(node, keyword)
		case len(nonnull) != 1 || !nullable:
			node["x-go-type"] = "json.RawMessage"
		}
	}
	return kind, nullable
}

func projectScalar(node map[string]any, kind string) {
	switch kind {
	case "string":
		node["x-go-type"] = "string"
	case "integer":
		node["x-go-type"] = "int64"
	case "number":
		node["x-go-type"] = "float64"
	case "boolean":
		node["x-go-type"] = "bool"
	}
}

func finalizeProjection(node map[string]any, kind string, nullable bool) {
	if node["x-go-type"] == "json.RawMessage" {
		delete(node, "anyOf")
		delete(node, "oneOf")
		delete(node, "type")
		node["x-go-type-skip-optional-pointer"] = true
	}
	if kind == "array" {
		node["x-go-type-skip-optional-pointer"] = true
	}
	if nullable {
		node["x-oapi-codegen-extra-tags"] = map[string]any{"nullable": "true"}
	}
	if len(node) == 0 {
		node["x-go-type"] = "json.RawMessage"
	}
}

func projectParameters(value any) {
	switch node := value.(type) {
	case []any:
		for _, child := range node {
			projectParameters(child)
		}
	case map[string]any:
		for key, child := range node {
			if key == "schema" || key == "itemSchema" {
				project(child)
			} else if key != "examples" && key != "example" {
				projectParameters(child)
			}
		}
	}
}

func mustMap(v any, label string) map[string]any {
	m, ok := v.(map[string]any)
	if !ok {
		panic(fmt.Sprintf("apigen: expected map for %s, got %T", label, v))
	}
	return m
}

func mustString(v any, label string) string {
	s, ok := v.(string)
	if !ok {
		panic(fmt.Sprintf("apigen: expected string for %s, got %T", label, v))
	}
	return s
}
