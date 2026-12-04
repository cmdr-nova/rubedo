package daemon

import (
	"context"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"
)

// SessionFilter is what a session query can ask of the daemon besides text.
// A nil field asks nothing.
type SessionFilter struct {
	Worktree, Pinned, Archived, Children, Empty *bool
}

// FilterChip is one active token of a listing's filter, marked when typed in
// the search rather than inherited from the saved default.
type FilterChip struct {
	Token string
	Typed bool
}

// FilterSuggestion is one token completion offered while typing a filter.
type FilterSuggestion struct {
	Token, Description string
}

var sessionFilterNames = [...]string{"worktree", "pinned", "archived", "children", "empty"}

var sessionFilterSuggestions = []FilterSuggestion{
	{"is:worktree", "only worktrees"},
	{"-is:worktree", "hide worktrees"},
	{"is:pinned", "only pinned"},
	{"-is:pinned", "hide pinned"},
	{"is:archived", "only archived"},
	{"-is:archived", "hide archived"},
	{"is:children", "only child sessions"},
	{"-is:children", "hide child sessions"},
	{"is:empty", "only empty sessions"},
	{"-is:empty", "hide empty sessions"},
}

// fields are the filter's values in the order of sessionFilterNames.
func (f *SessionFilter) fields() [len(sessionFilterNames)]**bool {
	return [...]**bool{&f.Worktree, &f.Pinned, &f.Archived, &f.Children, &f.Empty}
}

// SessionFilterOptions returns every filter token with its description.
func SessionFilterOptions() []FilterSuggestion {
	return slices.Clone(sessionFilterSuggestions)
}

func parseSessionToken(word string) (field int, value, ok bool) {
	name, found := strings.CutPrefix(strings.TrimPrefix(strings.ToLower(word), "-"), "is:")
	if name == "wt" {
		name = "worktree"
	}
	at := slices.Index(sessionFilterNames[:], name)
	if !found || at < 0 {
		return 0, false, false
	}
	return at, !strings.HasPrefix(word, "-"), true
}

// ParseSessionQuery takes the filter tokens out of a query, `is:worktree` or
// `-is:pinned`, and returns the text left and the filter they ask for. `wt`
// stands for worktree. A word that is not a known token stays text.
func ParseSessionQuery(query string) (string, SessionFilter) {
	var filter SessionFilter
	var words []string
	for word := range strings.FieldsSeq(query) {
		if at, value, ok := parseSessionToken(word); ok {
			*filter.fields()[at] = new(value)
		} else {
			words = append(words, word)
		}
	}
	return strings.Join(words, " "), filter
}

// SetToken returns f with the field named by token set (or cleared if token is invalid).
func (f SessionFilter) SetToken(token string) (SessionFilter, int, bool) {
	at, value, ok := parseSessionToken(token)
	if !ok {
		return f, 0, false
	}
	*f.fields()[at] = new(value)
	return f, at, true
}

// ClearField returns f with field at cleared.
func (f SessionFilter) ClearField(at int) SessionFilter {
	if at >= 0 && at < len(sessionFilterNames) {
		*f.fields()[at] = nil
	}
	return f
}

// ToggleToken applies or clears one filter token in typed against defaults.
func (f SessionFilter) ToggleToken(token string, defaults SessionFilter) (SessionFilter, int, bool) {
	at, value, ok := parseSessionToken(token)
	if !ok {
		return f, 0, false
	}
	cur := *f.fields()[at]
	def := *defaults.fields()[at]
	if (cur != nil && *cur == value) || (cur != nil && def != nil && *def == value) {
		*f.fields()[at] = nil
		return f, at, false
	}
	if cur == nil && def != nil && *def == value {
		return f, at, false
	}
	*f.fields()[at] = new(value)
	return f, at, true
}

// ExtractCompletedTokens promotes filter tokens followed by whitespace out of query.
func ExtractCompletedTokens(query string) (clean string, promoted SessionFilter, order []int, changed bool) {
	last, _ := utf8.DecodeLastRuneInString(query)
	endsWithSpace := unicode.IsSpace(last)
	words := strings.Fields(query)
	var kept []string
	for i, word := range words {
		isLast := i == len(words)-1 && !endsWithSpace
		if !isLast {
			if at, value, ok := parseSessionToken(word); ok {
				*promoted.fields()[at] = new(value)
				order = append(order, at)
				changed = true
				continue
			}
		}
		kept = append(kept, word)
	}
	if !changed {
		return query, SessionFilter{}, nil, false
	}
	clean = strings.Join(kept, " ")
	if endsWithSpace && clean != "" {
		clean += " "
	}
	return clean, promoted, order, true
}

// RemoveSessionSpan removes the rune span [start:end] after a token moves into chips.
func RemoveSessionSpan(query string, start, end int) (string, int) {
	runes := []rune(query)
	start = max(0, min(start, len(runes)))
	end = max(start, min(end, len(runes)))
	before := strings.TrimRightFunc(string(runes[:start]), unicode.IsSpace)
	after := strings.TrimLeftFunc(string(runes[end:]), unicode.IsSpace)
	if before == "" {
		return after, 0
	}
	if after == "" {
		return before + " ", len([]rune(before)) + 1
	}
	return before + " " + after, len([]rune(before)) + 1
}

// Over is the filter with every field that typed names replaced by typed's.
func (f SessionFilter) Over(typed SessionFilter) SessionFilter {
	own, asked := f.fields(), typed.fields()
	for i := range own {
		if *asked[i] != nil {
			*own[i] = *asked[i]
		}
	}
	return f
}

func filterToken(name string, on bool) string {
	if on {
		return "is:" + name
	}
	return "-is:" + name
}

// Equal reports whether f and other ask the same value for every field.
func (f SessionFilter) Equal(other SessionFilter) bool {
	a, b := f.fields(), other.fields()
	for i := range a {
		if (*a[i] == nil) != (*b[i] == nil) || (*a[i] != nil && **a[i] != **b[i]) {
			return false
		}
	}
	return true
}

// Tokens are the words that ask for the filter, in a fixed order.
func (f SessionFilter) Tokens() []string {
	var tokens []string
	for i, value := range f.fields() {
		if *value != nil {
			tokens = append(tokens, filterToken(sessionFilterNames[i], **value))
		}
	}
	return tokens
}

// Chips are the filter's tokens, marking each field that typed named.
func (f SessionFilter) Chips(typed SessionFilter) []FilterChip {
	var chips []FilterChip
	asked := typed.fields()
	for i, value := range f.fields() {
		if *value != nil {
			chips = append(chips, FilterChip{
				Token: filterToken(sessionFilterNames[i], **value),
				Typed: *asked[i] != nil,
			})
		}
	}
	return chips
}

// SuggestSessionTokensAt returns filter completions for the word at cursor (a
// rune offset in query), along with that word's rune span. Complete tokens and
// plain words yield no suggestions.
func SuggestSessionTokensAt(query string, cursor int) (start, end int, items []FilterSuggestion) {
	runes := []rune(query)
	cursor = max(0, min(cursor, len(runes)))
	start = cursor
	for start > 0 && !unicode.IsSpace(runes[start-1]) {
		start--
	}
	end = cursor
	for end < len(runes) && !unicode.IsSpace(runes[end]) {
		end++
	}
	word := strings.ToLower(string(runes[start:end]))
	if word == "" || (!strings.HasPrefix(word, "-") && !strings.HasPrefix(word, "is")) {
		return 0, 0, nil
	}
	if slices.ContainsFunc(sessionFilterSuggestions, func(s FilterSuggestion) bool { return s.Token == word }) {
		return 0, 0, nil
	}
	switch word {
	case "is:wt":
		word = "is:worktree"
	case "-is:wt":
		word = "-is:worktree"
	}
	for _, s := range sessionFilterSuggestions {
		if strings.HasPrefix(s.Token, word) {
			items = append(items, s)
		}
	}
	if len(items) == 0 {
		return 0, 0, nil
	}
	return start, end, items
}

// ApplySessionSuggestion replaces the rune span [start:end] with token and a
// trailing space when needed, returning the updated query and cursor position.
func ApplySessionSuggestion(query string, start, end int, token string) (string, int) {
	runes := []rune(query)
	start = max(0, min(start, len(runes)))
	end = max(start, min(end, len(runes)))
	tail := string(runes[end:])
	if !strings.HasPrefix(tail, " ") {
		tail = " " + tail
	}
	tokRunes := []rune(token)
	return string(runes[:start]) + token + tail, start + len(tokRunes) + 1
}

// defaultsApply reports whether a query still lists under the saved default
// filter: only while its search text is empty and it does not ask for
// children, which mostly work in worktrees.
func defaultsApply(typed SessionFilter, text string) bool {
	return strings.TrimSpace(text) == "" && (typed.Children == nil || !*typed.Children)
}

// InheritedDefaults is the saved filter a query starts from: the saved filter
// while the query keeps it, else nothing. Typing a search therefore lists
// everything the typed tokens do not exclude, so a browse default never hides
// a match.
func InheritedDefaults(saved, typed SessionFilter, text string) SessionFilter {
	if defaultsApply(typed, text) {
		return saved
	}
	return SessionFilter{}
}

// AppliedFilter is the filter a listing is under: the saved defaults when a
// query keeps them, then the tokens typed in the search.
func AppliedFilter(saved, typed SessionFilter, text string) SessionFilter {
	return InheritedDefaults(saved, typed, text).Over(typed)
}

// KeepsPins is whether a listing may add the pinned sessions it leaves out:
// only a filter that is no more than leaving worktrees or empty sessions out,
// so one that names a pin, an archive, or children stays exact.
func (f SessionFilter) KeepsPins() bool {
	hides := func(field *bool) bool { return field != nil && !*field }
	asks := func(field *bool) bool { return field != nil && *field }
	return (hides(f.Worktree) || hides(f.Empty)) && !asks(f.Worktree) && !asks(f.Empty) &&
		f.Pinned == nil && !asks(f.Archived) && !asks(f.Children)
}

// ListSessionsUnder lists sessions under the filter: roots, or only the
// children it asks for. With keepPins, pinned sessions left out by the saved
// worktree/empty exclusions come too, so a pin never disappears by default.
func ListSessionsUnder(ctx context.Context, conn *Connection, filter SessionFilter, keepPins bool) ([]Session, error) {
	scope := "roots"
	if filter.Children != nil && *filter.Children {
		scope = "all"
	}
	query := protocol.ListSessionsParams{Scope: new(scope), Worktree: filter.Worktree, Pinned: filter.Pinned, Archived: filter.Archived, Children: filter.Children, Empty: filter.Empty}
	sessions, err := listSessions(ctx, conn, query)
	if err != nil || !keepPins || !filter.KeepsPins() {
		return sessions, err
	}
	pinned, err := listSessions(ctx, conn, protocol.ListSessionsParams{Scope: new("roots"), Pinned: new(true), Archived: filter.Archived, Children: filter.Children})
	if err != nil {
		return nil, err
	}
	listed := map[string]bool{}
	for _, session := range sessions {
		listed[session.ID] = true
	}
	for _, session := range pinned {
		if !listed[session.ID] {
			sessions = append(sessions, session)
		}
	}
	return sessions, nil
}
