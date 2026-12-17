// The composer's command menu completes a $skill mention in place, and decides
// whether a typed slash line is a command or a prompt. Both are pure over the
// draft and the loaded catalog, so they are checked here rather than through a
// daemon turn.
package tui

import (
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

var routingSkills = []daemon.SessionCommand{
	{Name: "/review-patch", SkillName: "review-patch", Description: "Review the patch."},
	{Name: "/release", SkillName: "release", Description: "Cut a release."},
	{Name: "/jobs", Description: "List jobs."},
}

// routingProse draws text that holds no mention and opens no code span, so
// the only mentions in a draft are the ones the property places.
func routingProse(rt *rapid.T, label string) string {
	return strings.Join(rapid.SliceOfN(rapid.SampledFrom([]string{"check", "界", "with", "a.", "on"}), 0, 3).Draw(rt, label), " ")
}

func routingPartial(rt *rapid.T, label string) string {
	skill := rapid.SampledFrom([]string{"review-patch", "release"}).Draw(rt, label+" skill")
	return skill[:rapid.IntRange(0, len(skill)).Draw(rt, label+" typed")]
}

// firstSkillMatch is the completion the menu highlights first: catalog order.
func firstSkillMatch(partial string) string {
	for _, command := range routingSkills {
		if command.SkillName != "" && strings.HasPrefix(command.SkillName, partial) {
			return command.SkillName
		}
	}
	return ""
}

func TestCommandMenuCompletesOnlyTheMentionAtTheCursor(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		before := routingProse(rt, "before")
		if before != "" {
			before += " "
		}
		partial := routingPartial(rt, "mention")
		after := ""
		if rapid.Bool().Draw(rt, "text after") {
			after = " " + routingProse(rt, "after") + " $" + firstSkillMatch("")[:1]
		}
		input := before + "$" + partial + after
		cursor := utf8.RuneCountInString(before + "$" + partial)
		menu := CommandMenuModel{Catalog: routingSkills}
		var got string
		var gotCursor int
		consumed := menu.OnKey(tea.KeyPressMsg{Code: tea.KeyTab}, input, cursor, func(text string, at int) { got, gotCursor = text, at }, func(string) { rt.Fatal("tab submitted the draft") })
		name := "$" + firstSkillMatch(partial)
		if after == "" {
			name += " "
		}
		want := before + name + after
		if !consumed || got != want || gotCursor != utf8.RuneCountInString(before+name) {
			rt.Fatalf("tab on %q at %d gave %q at %d, want %q at %d", input, cursor, got, gotCursor, want, utf8.RuneCountInString(before+name))
		}
	})
}

func TestCommandMenuEscapeClosesOnlyTheMentionItWasOn(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		first := routingPartial(rt, "first")
		second := routingPartial(rt, "second")
		head := routingProse(rt, "head") + " $" + first
		input := head + " " + routingProse(rt, "middle") + " $" + second
		firstCursor, secondCursor := utf8.RuneCountInString(head), utf8.RuneCountInString(input)
		closed, open := firstCursor, secondCursor
		if rapid.Bool().Draw(rt, "escape the second") {
			closed, open = open, closed
		}
		menu := CommandMenuModel{Catalog: routingSkills}
		if len(menu.Matches(input, closed)) == 0 || len(menu.Matches(input, open)) == 0 {
			rt.Fatalf("draft %q offers no completion at both mentions", input)
		}
		menu.OnKey(tea.KeyPressMsg{Code: tea.KeyEscape}, input, closed, func(string, int) {}, func(string) {})
		if len(menu.Matches(input, closed)) != 0 {
			rt.Fatalf("escape left the menu open at %d in %q", closed, input)
		}
		if len(menu.Matches(input, open)) == 0 {
			rt.Fatalf("escape at %d hid the other mention's menu at %d in %q", closed, open, input)
		}
	})
}

// Text after a command that declares no arguments is a prompt starting with
// that name; only a command that takes arguments runs with typed text.
func TestTypedTextAfterAnArgumentlessCatalogCommandIsAPrompt(t *testing.T) {
	model := newTestChatModel(t, &daemon.Session{ID: "s"})
	model.CommandMenu.Catalog = []daemon.SessionCommand{
		{Name: "/jobs", Description: "List jobs."},
		{Name: "/grep", Description: "Search.", Arguments: []daemon.CommandArgument{{Name: "pattern", Type: "string"}}},
	}
	property.Check(t, func(rt *rapid.T) {
		name := rapid.SampledFrom([]string{"/jobs", "/grep", "/nope"}).Draw(rt, "name")
		typed := rapid.SampledFrom([]string{"", " ", " is broken", " a\tb"}).Draw(rt, "after")
		input := name + typed
		hasText := strings.TrimSpace(typed) != ""
		known := slices.IndexFunc(model.CommandMenu.Catalog, func(c daemon.SessionCommand) bool { return c.Name == name })
		want := known >= 0 && (!hasText || len(model.CommandMenu.Catalog[known].Arguments) > 0)
		if got := model.isRecognizedCommand(input); got != want {
			rt.Fatalf("isRecognizedCommand(%q) = %v, want %v", input, got, want)
		}
	})
}
