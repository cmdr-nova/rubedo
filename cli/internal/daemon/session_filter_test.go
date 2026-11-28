package daemon

import (
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/property"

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
}

// notTokens look like tokens and stay text.
var notTokens = []string{"is:bogus", "-pinned", "is:", "wt", "is:worktree:x", "fix", "auth", "bug"}

func asked(f SessionFilter) map[string]bool {
	out := map[string]bool{}
	for i, value := range f.fields() {
		if *value != nil {
			out[sessionFilterNames[i]] = **value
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
		if len(got) != len(want) {
			r.Fatalf("filter %v, want %v", got, want)
		}
		for field, value := range want {
			if has, ok := got[field]; !ok || has != value {
				r.Fatalf("filter %v, want %v", got, want)
			}
		}
	})
}

func TestTypedFilterReplacesOnlyTheFieldsItNames(t *testing.T) {
	filter := rapid.Custom(func(r *rapid.T) SessionFilter {
		var f SessionFilter
		for _, field := range f.fields() {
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
		for field, value := range asked(typed) {
			want[field] = value
		}
		got := asked(base.Over(typed))
		if len(got) != len(want) {
			r.Fatalf("over %v, want %v", got, want)
		}
		for field, value := range want {
			if got[field] != value {
				r.Fatalf("over %v, want %v", got, want)
			}
		}
		for field, value := range asked(base) {
			if before[field] != value {
				r.Fatalf("Over changed the filter it started from: %v, was %v", asked(base), before)
			}
		}
	})
}

func TestSuggestSessionTokensAt(t *testing.T) {
	for _, tc := range []struct {
		query  string
		cursor int
		want   []string
		span   [2]int
	}{
		{"", 0, nil, [2]int{0, 0}},
		{"auth", 4, nil, [2]int{0, 0}},
		{"i", 1, nil, [2]int{0, 0}},
		{"is", 2, []string{"is:worktree", "is:pinned", "is:archived"}, [2]int{0, 2}},
		{"auth is:", 8, []string{"is:worktree", "is:pinned", "is:archived"}, [2]int{5, 8}},
		{"-", 1, []string{"-is:worktree", "-is:pinned", "-is:archived"}, [2]int{0, 1}},
		{"-is:w", 5, []string{"-is:worktree"}, [2]int{0, 5}},
		{"is:wt", 5, []string{"is:worktree"}, [2]int{0, 5}},
		{"is:worktree", 11, nil, [2]int{0, 0}},
		{"is:worktree ", 12, nil, [2]int{0, 0}},
		{"auth is:p bug", 9, []string{"is:pinned"}, [2]int{5, 9}},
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
