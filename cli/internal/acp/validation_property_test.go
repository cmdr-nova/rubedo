package acp

import (
	"encoding/json"
	"maps"
	"slices"
	"testing"

	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// A valid prompt block of each kind ACP lets an editor send, with every
// optional field it may carry.
func validBlock(t *rapid.T) map[string]any {
	meta := map[string]any{"source": "editor"}
	switch rapid.SampledFrom([]string{blockText, blockImage, blockResourceLink, blockResource}).Draw(t, "kind") {
	case blockText:
		return map[string]any{"type": blockText, "text": rapid.SampledFrom([]string{"", "hello", "/compact", "ü\n"}).Draw(t, "text"), "_meta": meta}
	case blockImage:
		return map[string]any{"type": blockImage, "mimeType": "image/png", "data": "iVBORw0KGgo=", "uri": "file:///tmp/a.png", "annotations": map[string]any{}}
	case blockResourceLink:
		uri := rapid.SampledFrom([]string{"file:///work/a%20b.go", "file://localhost/work/x", "https://example.com/doc", "mailto:a@b"}).Draw(t, "uri")
		return map[string]any{"type": blockResourceLink, "uri": uri, "name": "a.go", "mimeType": "text/x-go", "title": "A", "description": "d", "size": 12}
	default:
		resource := map[string]any{"uri": "file:///work/a.go", "mimeType": "text/plain"}
		if rapid.Bool().Draw(t, "blob") {
			resource["blob"] = "AAEC"
		} else {
			resource["text"] = "package a"
		}
		return map[string]any{"type": blockResource, "resource": resource}
	}
}

// breakBlock changes one thing the contract refuses, and names it.
func breakBlock(t *rapid.T, block map[string]any) string {
	kind := block["type"].(string)
	required := map[string][]string{blockText: {"text"}, blockImage: {"mimeType", "data"}, blockResourceLink: {"uri", "name"}, blockResource: {"resource"}}[kind]
	choices := []string{"unknown type", "missing type", "required null", "required dropped", "required number"}
	optional := slices.Sorted(maps.Keys(block))
	optional = slices.DeleteFunc(optional, func(key string) bool { return key == "type" || slices.Contains(required, key) })
	if len(optional) > 0 {
		choices = append(choices, "optional mistyped")
	}
	switch kind {
	case blockResourceLink:
		choices = append(choices, "relative file", "file with query", "remote file host", "no scheme", "negative size")
	case blockResource:
		choices = append(choices, "text and blob", "neither text nor blob", "resource not an object")
	}
	choice := rapid.SampledFrom(choices).Draw(t, "break")
	key := rapid.SampledFrom(required).Draw(t, "required key")
	switch choice {
	case "unknown type":
		block["type"] = rapid.SampledFrom([]string{"audio", "Text", ""}).Draw(t, "type")
	case "missing type":
		delete(block, "type")
	case "required null":
		block[key] = nil
	case "required dropped":
		delete(block, key)
	case "required number":
		block[key] = 7
	case "optional mistyped":
		block[rapid.SampledFrom(optional).Draw(t, "optional key")] = []any{1}
	case "relative file":
		block["uri"] = "file:work/a.go"
	case "file with query":
		block["uri"] = "file:///work/a.go?x=1"
	case "remote file host":
		block["uri"] = "file://elsewhere/work/a.go"
	case "no scheme":
		block["uri"] = "/work/a.go"
	case "negative size":
		block["size"] = -1
	case "text and blob":
		resource := block["resource"].(map[string]any)
		resource["text"], resource["blob"] = "a", "AA=="
	case "neither text nor blob":
		resource := block["resource"].(map[string]any)
		delete(resource, "text")
		delete(resource, "blob")
	case "resource not an object":
		block["resource"] = "file:///work/a.go"
	}
	return choice
}

// TestPromptBlocksAreCheckedBeforeAdmission builds prompts of valid blocks of
// every kind, then breaks one constraint in one block. A valid prompt is
// translated block for block, with no ACP field name left for the daemon to
// misread; a prompt with any broken block is refused whole, so nothing is
// admitted from it.
func TestPromptBlocksAreCheckedBeforeAdmission(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		blocks := rapid.SliceOfN(rapid.Custom(validBlock), 1, 4).Draw(t, "blocks")
		broken := ""
		if rapid.Bool().Draw(t, "broken") {
			broken = breakBlock(t, blocks[rapid.IntRange(0, len(blocks)-1).Draw(t, "broken block")])
		}
		raw := make([]json.RawMessage, len(blocks))
		for i, block := range blocks {
			raw[i], _ = json.Marshal(block)
		}
		translated, err := translatePrompt(raw)
		if broken != "" {
			if err == nil {
				t.Fatalf("%s accepted: %s", broken, raw)
			}
			return
		}
		if err != nil || len(translated) != len(raw) {
			t.Fatalf("valid prompt refused: %v %s", err, raw)
		}
		for _, block := range translated {
			var fields map[string]any
			_ = json.Unmarshal(block, &fields)
			for _, acpName := range []string{"mimeType", "_meta"} {
				if _, left := fields[acpName]; left {
					t.Fatalf("block kept the ACP name %s: %s", acpName, block)
				}
			}
		}
	})
}

// TestOnlyASoleExactCompactBlockIsTheCommand generates prompts of zero to
// three blocks around the compact command. Only a prompt that is exactly one
// text block reading /compact runs the command; anything else, a /compact
// beside other text included, goes to the model as written.
func TestOnlyASoleExactCompactBlockIsTheCommand(t *testing.T) {
	texts := []string{"/compact", " /compact ", "/Compact", "/compact now", "compact", "keep this text", ""}
	property.Check(t, func(t *rapid.T) {
		count := rapid.IntRange(0, 3).Draw(t, "blocks")
		raw := make([]json.RawMessage, count)
		exact := 0
		for i := range raw {
			text := rapid.SampledFrom(texts).Draw(t, "text")
			kind := rapid.SampledFrom([]string{blockText, blockText, blockResourceLink}).Draw(t, "kind")
			if kind == blockText && text == "/compact" {
				exact++
			}
			raw[i], _ = json.Marshal(map[string]any{"type": kind, "text": text, "name": text, "uri": "file:///work/a"})
		}
		want := count == 1 && exact == 1
		if got := isCompactPrompt(raw); got != want {
			t.Fatalf("isCompactPrompt(%s) = %v, want %v", raw, got, want)
		}
	})
}
