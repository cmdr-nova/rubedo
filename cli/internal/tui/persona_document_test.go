package tui

// Persona documents are a lossless editor presentation, not a flattened export.
import (
	"reflect"
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"

	"pgregory.net/rapid"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
)

func TestPersonaDocumentPreservesAuthoredFields(t *testing.T) {
	metadata := rapid.StringOfN(rapid.RuneFrom([]rune("#:'\"\\-&@?{}[]\u0085\u2028\u2029\uFEFF"), unicode.L, unicode.M, unicode.N, unicode.S, unicode.Zs), 0, 12, 48)
	bodyParts := rapid.SliceOfN(rapid.SampledFrom([]string{"# Title", "αβ", "🪻", "界", "\n", "\r\n", "\r", "\n---\n", "\x00", "  ", "\t", "\u2028", "\u0301"}), 0, 32)
	property.Check(t, func(t *rapid.T) {
		workspace := rapid.SampledFrom([]string{"", "/workspace/β?a=b&c"}).Draw(t, "scope")
		body := strings.Join(bodyParts.Draw(t, "body parts"), "")
		var model, effort *string
		if rapid.Bool().Draw(t, "has model") {
			model = new(rapid.SampledFrom([]string{"test/model", "codex/future-model", "未知/侘び寂び"}).Draw(t, "model"))
		}
		if rapid.Bool().Draw(t, "has effort") {
			effort = new(rapid.SampledFrom([]string{"none", "medium", "unknown-effort", "null", "true", "2026-11-25"}).Draw(t, "effort"))
		}
		includes := []string{}
		for _, title := range rapid.SliceOfN(metadata, 0, 7).Draw(t, "include names") {
			includes = append(includes, "../blocks/chunk-"+title+".md")
		}
		policy := &protocol.PersonaCompactionPolicy{
			Mode:         rapid.SampledFrom([]string{"augment", "replace_system"}).Draw(t, "compaction mode"),
			Instructions: "x" + rapid.StringOfN(rapid.RuneFrom([]rune("α🪻界\t\n\u00a0\x00")), 0, 24, 48).Draw(t, "compaction instructions"),
		}
		want := daemon.PersonaWrite{
			Workspace: workspace, Name: "Name " + metadata.Draw(t, "name"), Description: metadata.Draw(t, "description"),
			Model: model, Effort: effort, Includes: includes, Body: body, Compaction: policy,
		}
		def := daemon.PersonaDefinition{
			Workspace: "/some other scope", ID: "identifier", Revision: 42, Source: "/source.md",
			Name: want.Name, Description: want.Description, Model: model, Effort: effort, Includes: includes,
			Instructions: "This is a different, composed result.", Body: &body, Compaction: policy,
		}
		if rapid.Bool().Draw(t, "omitted body") {
			def.Body = nil
			def.Instructions = body
		}
		if len(includes) == 0 && rapid.Bool().Draw(t, "nil includes") {
			def.Includes = nil
		}
		doc, err := personaDocument(def)
		if err != nil {
			t.Fatal(err)
		}
		if rapid.Bool().Draw(t, "CRLF header") {
			if !strings.HasSuffix(doc, body) {
				t.Fatalf("not authored body: %q", doc)
			}
			doc = strings.ReplaceAll(doc[:len(doc)-len(body)], "\n", "\r\n") + body
		}
		got, err := parsePersonaDocument(doc, workspace)
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("document %q: got %#v, want %#v, err = %v", doc, got, want, err)
		}
	})
}

func TestPersonaDocumentBuiltinCompactionIsOmittedOrNull(t *testing.T) {
	def := daemon.PersonaDefinition{Name: "Ada", Instructions: "Keep it useful."}
	doc, err := personaDocument(def)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(doc, "compaction:") {
		t.Fatalf("built-in policy was serialized: %s", doc)
	}
	for _, source := range []string{doc, "---\nname: Ada\ncompaction: null\n---\nKeep it useful."} {
		got, err := parsePersonaDocument(source, "")
		if err != nil || got.Compaction != nil {
			t.Fatalf("built-in document parsed as %#v, err = %v", got.Compaction, err)
		}
	}
}

func TestPersonaDocumentRejectsMalformedAndNonAuthorFields(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		body := rapid.StringN(0, 40, 160).Draw(t, "body")
		field := rapid.SampledFrom([]string{"id", "workspace", "revision", "source", "body", "instructions", "archived", "typo"}).Draw(t, "field")
		bad := []string{
			"name: [unclosed",
			"- name",
			"name: Ada\n'name': Bea",
			"name: Ada\n" + field + ": injected",
			"name: &anchor Ada",
			"name: &anchor Ada\ndescription: *anchor",
			"!alias {name: Ada}",
			"!alias name: Ada",
			"name: !alias Ada",
			"name: Ada\nincludes: !alias [block.md]",
			"name: Ada\nincludes: [&block block.md, *block]",
			"name: Ada\nincludes: [!alias block.md]",
			"name: Ada\nincludes: block.md",
			"name: Ada\nincludes: [null]",
			"name: Ada\nmodel: {profile: codex}",
			"name: Ada\neffort: 2",
			"name: Ada\ncompaction: []",
			"name: Ada\ncompaction: {mode: unknown, instructions: keep this}",
			"name: Ada\ncompaction: {mode: augment}",
			"name: Ada\ncompaction: {mode: augment, instructions: '  '} ",
			"name: Ada\n...\nnot-a-document",
		}
		for _, frontmatter := range bad {
			if _, err := parsePersonaDocument("---\n"+frontmatter+"\n---\n"+body, ""); err == nil {
				t.Fatalf("accepted invalid frontmatter %q", frontmatter)
			}
		}
		for _, doc := range []string{"# No frontmatter\n" + body, "---\nname: Ada\n", "---\nname: Ada\n---\n\xff"} {
			if _, err := parsePersonaDocument(doc, ""); err == nil {
				t.Fatalf("accepted invalid document %q", doc)
			}
		}
	})
}

func TestPersonaDocumentArbitraryBytesNeverEscapeScope(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		const workspace = "/target workspace"
		data := string(rapid.SliceOfN(rapid.Byte(), 0, 512).Draw(t, "arbitrary bytes"))
		for _, candidate := range []string{data, "---\nname: Ada\n" + data + "\n---\nBody"} {
			got, err := parsePersonaDocument(candidate, workspace)
			if err == nil && (!utf8.ValidString(candidate) || got.Workspace != workspace) {
				t.Fatalf("accepted invalid encoding or scope in %q: %+v", candidate, got)
			}
		}
	})
}

// A YAML node carries an explicit tag before validating the scalar value.
func TestPersonaDocumentRejectsMalformedExplicitNull(t *testing.T) {
	const doc = "---\nname: Ada\neffort: !!null unrecognized-level\n---\nbody"
	if _, err := parsePersonaDocument(doc, ""); err == nil {
		t.Fatal("explicit null tag silently erased an invalid effort scalar")
	}
}

func TestPersonaDocumentRejectsOversizeInput(t *testing.T) {
	for name, document := range map[string]string{
		"document":    "---\nname: Ada\n---\n" + strings.Repeat("a", maxPersonaDocumentBytes),
		"frontmatter": "---\nname: Ada\n#" + strings.Repeat("a", maxPersonaFrontmatterBytes) + "\n---\nbody",
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := parsePersonaDocument(document, ""); err == nil {
				t.Fatalf("accepted %d-byte oversized persona %s", len(document), name)
			}
		})
	}
}
