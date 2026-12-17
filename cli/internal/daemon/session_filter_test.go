package daemon

import (
	"maps"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// tokenMeaning is what each spelling of a filter token asks for, the model
// ParseSessionQuery is checked against: field, then the value it asks for.
var tokenMeaning = map[string]struct {
	field string
	value bool
}{
	"is:worktree":  {"worktree", true},
	"-is:worktree": {"worktree", false},
	"is:wt":        {"worktree", true},
	"-is:wt":       {"worktree", false},
	"IS:Worktree":  {"worktree", true},
	"is:pinned":    {"pinned", true},
	"-is:pinned":   {"pinned", false},
	"is:archived":  {"archived", true},
	"-is:archived": {"archived", false},
	"is:children":  {"children", true},
	"-is:children": {"children", false},
	"IS:Children":  {"children", true},
	"is:empty":     {"empty", true},
	"-is:empty":    {"empty", false},
}

// notTokens look like tokens and stay text.
var notTokens = []string{"is:bogus", "-pinned", "is:", "wt", "is:worktree:x", "fix", "auth", "bug"}

func asked(f SessionFilter) map[string]bool {
	out := map[string]bool{}
	for name, value := range map[string]*bool{"worktree": f.Worktree, "pinned": f.Pinned, "archived": f.Archived, "children": f.Children, "empty": f.Empty} {
		if value != nil {
			out[name] = *value
		}
	}
	return out
}

func TestParseSessionQueryTakesOnlyKnownTokens(t *testing.T) {
	spellings := make([]string, 0, len(tokenMeaning))
	for spelling := range tokenMeaning {
		spellings = append(spellings, spelling)
	}
	slices.Sort(spellings)
	property.Check(t, func(r *rapid.T) {
		words := rapid.SliceOfN(rapid.SampledFrom(append(spellings, notTokens...)), 0, 8).Draw(r, "words")
		var text []string
		want := map[string]bool{}
		for _, word := range words {
			if meaning, ok := tokenMeaning[word]; ok {
				want[meaning.field] = meaning.value
			} else {
				text = append(text, word)
			}
		}
		gotText, filter := ParseSessionQuery(strings.Join(words, "  "))
		if gotText != strings.Join(text, " ") {
			r.Fatalf("text %q, want %q", gotText, strings.Join(text, " "))
		}
		got := asked(filter)
		if !maps.Equal(got, want) {
			r.Fatalf("filter %v, want %v", got, want)
		}
	})
}

func TestTypedFilterReplacesOnlyTheFieldsItNames(t *testing.T) {
	filter := rapid.Custom(func(r *rapid.T) SessionFilter {
		var f SessionFilter
		for _, field := range sessionFilterFields(&f) {
			if rapid.Bool().Draw(r, "named") {
				*field = new(rapid.Bool().Draw(r, "value"))
			}
		}
		return f
	})
	property.Check(t, func(r *rapid.T) {
		base, typed := filter.Draw(r, "base"), filter.Draw(r, "typed")
		before := asked(base)
		want := asked(base)
		maps.Copy(want, asked(typed))
		got := asked(base.Over(typed))
		if !maps.Equal(got, want) {
			r.Fatalf("over %v, want %v", got, want)
		}
		if after := asked(base); !maps.Equal(before, after) {
			r.Fatalf("Over changed the filter it started from: %v, was %v", after, before)
		}
	})
}

func TestAppliedFilterKeepsSavedDefaultsOnlyWhileTheQueryKeepsThem(t *testing.T) {
	_, saved := ParseSessionQuery("-is:worktree -is:archived")
	for _, tc := range []struct {
		name   string
		search string
		typed  string
		want   string
	}{
		{"an empty query keeps the saved filter", "", "", "-is:worktree -is:archived"},
		{"searching drops the saved filter", "auth", "", ""},
		{"a typed token still applies while searching", "auth", "-is:worktree", "-is:worktree"},
		{"children drops the saved worktree default", "", "is:children", "is:children"},
		{"children left out keeps the saved filter", "", "-is:children", "-is:worktree -is:archived -is:children"},
		{"a typed token combines with the saved filter", "", "is:pinned", "-is:worktree is:pinned -is:archived"},
	} {
		_, typed := ParseSessionQuery(tc.typed)
		if got := strings.Join(AppliedFilter(saved, typed, tc.search).Tokens(), " "); got != tc.want {
			t.Errorf("%s: applied %q, want %q", tc.name, got, tc.want)
		}
	}

	// The menu toggles against what a query is actually under.
	_, none := ParseSessionQuery("")
	if !InheritedDefaults(saved, none, "auth").Equal(SessionFilter{}) {
		t.Errorf("searching inherited %q, want nothing", InheritedDefaults(saved, none, "auth").Tokens())
	}
	if !InheritedDefaults(saved, none, "").Equal(saved) {
		t.Errorf("an empty query inherited %q, want the saved filter", InheritedDefaults(saved, none, "").Tokens())
	}
}

func TestSuggestSessionTokensAt(t *testing.T) {
	for _, tc := range []struct {
		query  string
		want   []string
		cursor int
		span   [2]int
	}{
		{"", nil, 0, [2]int{0, 0}},
		{"auth", nil, 4, [2]int{0, 0}},
		{"i", nil, 1, [2]int{0, 0}},
		{"is", []string{"is:worktree", "is:pinned", "is:archived", "is:children", "is:empty"}, 2, [2]int{0, 2}},
		{"auth is:", []string{"is:worktree", "is:pinned", "is:archived", "is:children", "is:empty"}, 10, [2]int{5, 8}},
		{"-", []string{"-is:worktree", "-is:pinned", "-is:archived", "-is:children", "-is:empty"}, 1, [2]int{0, 1}},
		{"is:c", []string{"is:children"}, 4, [2]int{0, 4}},
		{"-is:w", []string{"-is:worktree"}, 5, [2]int{0, 5}},
		{"is:wt", []string{"is:worktree"}, 5, [2]int{0, 5}},
		{"is:worktree", nil, 11, [2]int{0, 0}},
		{"is:worktree ", nil, 12, [2]int{0, 0}},
		{"auth is:p bug", []string{"is:pinned"}, 9, [2]int{5, 9}},
	} {
		start, end, items := SuggestSessionTokensAt(tc.query, tc.cursor)
		var got []string
		for _, item := range items {
			got = append(got, item.Token)
		}
		if !slices.Equal(got, tc.want) || [2]int{start, end} != tc.span {
			t.Errorf("SuggestSessionTokensAt(%q, %d) = ([%d:%d] %q), want ([%d:%d] %q)", tc.query, tc.cursor, start, end, got, tc.span[0], tc.span[1], tc.want)
		}
	}

	clean, pos := RemoveSessionSpan("auth is:w bug", 5, 9)
	if clean != "auth bug" || pos != 5 {
		t.Fatalf("RemoveSessionSpan mid = (%q, %d), want (%q, 5)", clean, pos, "auth bug")
	}
	clean, pos = RemoveSessionSpan("auth is:w", 5, 9)
	if clean != "auth " || pos != 5 {
		t.Fatalf("RemoveSessionSpan end = (%q, %d), want (%q, 5)", clean, pos, "auth ")
	}
	clean, promoted, _, changed := ExtractCompletedTokens("auth is:worktree ")
	if !changed || clean != "auth " || promoted.Worktree == nil || !*promoted.Worktree {
		t.Fatalf("ExtractCompletedTokens = (%v, %q, %+v)", changed, clean, promoted)
	}
}

func TestToggleFilterState(t *testing.T) {
	_, def := ParseSessionQuery("-is:worktree")
	var f SessionFilter
	f, _, added := f.ToggleToken("is:worktree", def)
	if !added || f.Worktree == nil || !*f.Worktree {
		t.Fatalf("first ToggleToken(is:worktree) = (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("-is:worktree", def)
	if added || f.Worktree != nil {
		t.Fatalf("ToggleToken(-is:worktree) should revert to nil under -is:worktree default, got (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("is:pinned", def)
	if !added || f.Pinned == nil || !*f.Pinned {
		t.Fatalf("ToggleToken(is:pinned) = (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("is:pinned", def)
	if added || f.Pinned != nil {
		t.Fatalf("second ToggleToken(is:pinned) should clear, got (%+v, %v)", f, added)
	}
}

func TestCompletedTokenBeforeEmSpace(t *testing.T) {
	clean, filter, order, changed := ExtractCompletedTokens("is:pinned\u2003")
	if !changed || clean != "" || filter.Pinned == nil || !*filter.Pinned || !slices.Equal(order, []int{1}) {
		t.Fatalf("got clean=%q, filter=%v, order=%v, changed=%v", clean, asked(filter), order, changed)
	}
}

func TestPromoteCompletedFilterWords(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		space := rapid.SampledFrom([]string{" ", "\t", "\u0085", "\u00a0", "\u2003", "\u3000"}).Draw(r, "separator")
		words := rapid.SliceOfN(rapid.SampledFrom([]string{"is:wt", "-is:worktree", "is:pinned", "-is:pinned", "is:archived", "is:children", "-is:children", "is:empty", "-is:empty", "café", "Å"}), 1, 12).Draw(r, "words")
		trailing := rapid.Bool().Draw(r, "completed")
		query := strings.Join(words, space)
		if trailing {
			query += space
		}
		var kept []string
		var order []int
		want := map[string]bool{}
		for i, word := range words {
			meaning, known := tokenMeaning[word]
			if !known || (i == len(words)-1 && !trailing) {
				kept = append(kept, word)
				continue
			}
			order = append(order, slices.Index([]string{"worktree", "pinned", "archived", "children", "empty"}, meaning.field))
			want[meaning.field] = meaning.value
		}
		text := query
		if len(order) > 0 {
			text = strings.Join(kept, " ")
			if text != "" && trailing {
				text += " "
			}
		}
		got, filter, indices, changed := ExtractCompletedTokens(query)
		if got != text || !maps.Equal(asked(filter), want) || !slices.Equal(indices, order) || changed != (len(order) > 0) {
			r.Fatalf("%q: got (%q, %v, %v, %t), want (%q, %v, %v, %t)", query, got, asked(filter), indices, changed, text, want, order, len(order) > 0)
		}
	})
}
