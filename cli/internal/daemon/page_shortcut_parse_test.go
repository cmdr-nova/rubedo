package daemon

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"testing"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// shortcutVerbs is the documented grammar of each page's slash shortcuts:
// the action a verb runs, the form field its trailing text fills, whether it
// names an item, and whether that text may be left out.
var shortcutVerbs = map[string]map[string]struct {
	action, field  string
	item, optional bool
}{
	"/work": {
		"add":    {action: "create", field: "title"},
		"edit":   {action: "edit", field: "title", item: true},
		"status": {action: "edit", field: "status", item: true},
		"remove": {action: "delete", item: true},
	},
	"/paperclips": {
		"acknowledge": {action: "acknowledge", item: true},
		"dismiss":     {action: "dismiss", item: true},
		"reply":       {action: "reply", field: "reply", item: true},
		"resolve":     {action: "resolve", field: "resolution", item: true, optional: true},
		"remove":      {action: "delete", item: true},
	},
}

func TestPageShortcutKeepsItsItemAndMultiwordText(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		command := rapid.SampledFrom([]string{"/work", "/paperclips"}).Draw(t, "command")
		verbs := shortcutVerbs[command]
		names := make([]string, 0, len(verbs))
		for name := range verbs {
			names = append(names, name)
		}
		verb := rapid.SampledFrom(names).Draw(t, "verb")
		grammar := verbs[verb]
		space := rapid.StringMatching(` {1,3}`)
		parts := []string{verb}
		id := rapid.Int64Range(1, 1<<40).Draw(t, "id")
		if grammar.item {
			parts = append(parts, strconv.FormatInt(id, 10))
		}
		text := ""
		if grammar.field != "" && (!grammar.optional || rapid.Bool().Draw(t, "with text")) {
			text = strings.Join(rapid.SliceOfN(rapid.StringMatching(`[a-zé]{1,6}`), 1, 4).Draw(t, "words"), " ")
			parts = append(parts, text)
		}
		var lineBuilder strings.Builder
		lineBuilder.WriteString(space.Draw(t, "leading"))
		for _, part := range parts {
			lineBuilder.WriteString(part)
			lineBuilder.WriteString(space.Draw(t, "gap"))
		}
		line := lineBuilder.String()
		got, err := parsePageShortcut(command, line)
		if err != nil {
			t.Fatalf("refused %s %q: %v", command, line, err)
		}
		wantID := ""
		if grammar.item {
			wantID = strconv.FormatInt(id, 10)
		}
		if got.action != grammar.action || got.field != grammar.field || got.id != wantID || got.text != text {
			t.Fatalf("%s %q parsed as %+v", command, line, got)
		}
	})
}

// Named refusals: each breaks one rule of the grammar.
func TestPageShortcutRefusesMalformedArguments(t *testing.T) {
	for _, scenario := range []struct{ command, arguments string }{
		{"/work", "add"},
		{"/work", "edit"},
		{"/work", "edit 0 title"},
		{"/work", "edit invalid title"},
		{"/work", "status 7"},
		{"/work", "remove 7 extra"},
		{"/work", "unknown 7"},
		{"/paperclips", "reply 7"},
		{"/paperclips", "acknowledge"},
		{"/paperclips", "dismiss 7 extra"},
		{"/paperclips", "remove -1"},
		{"/paperclips", "add title"},
	} {
		if parsed, err := parsePageShortcut(scenario.command, scenario.arguments); err == nil {
			t.Errorf("accepted %s %s as %+v", scenario.command, scenario.arguments, parsed)
		}
	}
}

// A shortcut may name an item beyond the loaded page. Its row is read by ID
// in the session's workspace and keeps the validator it was read at, so a
// later edit cannot overwrite a newer one.
func TestShortcutTargetIsReadInTheSessionWorkspaceWithItsValidator(t *testing.T) {
	for _, served := range []string{"77", "78"} {
		conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet || r.URL.Path != "/extensions/work/items/77" || r.URL.Query().Get("workspace") != "/work" {
				t.Errorf("unexpected request %s %s", r.Method, r.URL)
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.Header().Set("ETag", `"rev-3"`)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": served, "workspace": "/work", "title": "off page", "notes": "kept", "parent_id": nil, "session_id": nil, "run_id": nil,
				"status": "blocked", "revision": "rev-3", "created_at": "2026-10-03T00:00:00Z", "updated_at": "2026-10-03T00:00:00Z",
			})
		})
		row, err := shortcutRow(t.Context(), conn, &Session{ID: "s", Workspace: "/work"}, "/work", "77")
		if served != "77" {
			if err == nil {
				t.Fatalf("accepted item %s for target 77: %+v", served, row)
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		resource := row.wire.Resource
		if row.ID != "77" || row.Text != "off page" || row.Badge != "blocked" || resource == nil || resource.ETag != `"rev-3"` {
			t.Fatalf("captured row %+v resource %+v", row, resource)
		}
	}
}
