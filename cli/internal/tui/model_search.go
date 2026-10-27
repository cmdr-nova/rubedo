package tui

import (
	"albedo/cli/internal/daemon"
	"slices"
	"strings"
	"unicode"
)

// mergeModels lists seeds first, then the rest of listed, each id once. A
// listed entry lends its catalog facts to the seed of the same id.
func mergeModels(seeds []string, listed []daemon.Model) []daemon.Model {
	byID := make(map[string]daemon.Model, len(listed))
	for _, m := range listed {
		byID[m.ID] = m
	}
	seen := map[string]bool{"": true}
	var out []daemon.Model
	add := func(m daemon.Model) {
		if !seen[m.ID] {
			seen[m.ID] = true
			out = append(out, m)
		}
	}
	for _, id := range seeds {
		m, ok := byID[id]
		if !ok {
			m = daemon.Model{ID: id}
		}
		add(m)
	}
	for _, m := range listed {
		add(m)
	}
	return out
}

var searchNoise = strings.NewReplacer(" ", "", "-", "", "_", "", ".", "", ":", "", "/", "")

func searchKey(s string) string { return searchNoise.Replace(strings.ToLower(s)) }

// matchRank orders search matches, compared element by element: an exact id
// first, then the word-match tier sum, then the positional/compactness score.
type matchRank [3]int

func (a matchRank) compare(b matchRank) int { return slices.Compare(a[:], b[:]) }

type searchToken struct {
	start int
	text  string
}

func isTokenByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9')
}

func tokensOf(fl string) []searchToken {
	var out []searchToken
	i := 0
	for i < len(fl) {
		for i < len(fl) && !isTokenByte(fl[i]) {
			i++
		}
		if i >= len(fl) {
			break
		}
		start := i
		for i < len(fl) && isTokenByte(fl[i]) {
			i++
		}
		out = append(out, searchToken{start: start, text: fl[start:i]})
	}
	return out
}

func rangeHits(start, n int) []int {
	hits := make([]int, n)
	for i := range n {
		hits[i] = start + i
	}
	return hits
}

func matchWord(qw, rawField string) (rank matchRank, hits []int, ok bool) {
	fl := strings.ToLower(rawField)
	tokens := tokensOf(fl)
	if len(tokens) == 0 {
		return matchRank{}, nil, false
	}
	spaceWords := len(strings.Fields(fl))
	var b strings.Builder
	var foldedHits []int
	for _, t := range tokens {
		b.WriteString(t.text)
		for i := range len(t.text) {
			foldedHits = append(foldedHits, t.start+i)
		}
	}
	folded := b.String()

	// Tier 5: Exact match on whole folded field.
	if folded == qw {
		return matchRank{5, 2, 100}, foldedHits, true
	}

	// Tier 4: Prefix of whole folded field, or exact/prefix of a single token.
	if strings.HasPrefix(folded, qw) {
		return matchRank{4, 2, 100}, foldedHits[:len(qw)], true
	}
	for wi, t := range tokens {
		sub := 1
		if wi == 0 {
			sub = 2
		}
		if t.text == qw {
			return matchRank{4, sub, 95 - wi}, rangeHits(t.start, len(qw)), true
		}
		if strings.HasPrefix(t.text, qw) {
			return matchRank{4, sub, 85 - wi}, rangeHits(t.start, len(qw)), true
		}
	}

	// Tier 3: Contiguous word-prefix chain / initials across tokens of an
	// identifier/path (spaceWords == 1) or a 2-word label (spaceWords == 2).
	if spaceWords <= 2 && len(qw) >= 2 && len(tokens) >= 2 {
		maxSkip := 0
		if spaceWords == 1 && len(tokens) <= 5 {
			maxSkip = 1
		}
		var chain func(startTi, qi, ti, skips int) (int, []int, bool)
		chain = func(startTi, qi, ti, skips int) (int, []int, bool) {
			if qi == len(qw) {
				return 78 - startTi*2 - skips*8, nil, true
			}
			if ti >= len(tokens) {
				return 0, nil, false
			}
			t := tokens[ti]
			bestScore := 0
			var bestHits []int
			found := false
			maxL := min(len(t.text), len(qw)-qi)
			for L := maxL; L >= 1; L-- {
				if t.text[:L] == qw[qi:qi+L] {
					if sc, restHits, ok := chain(startTi, qi+L, ti+1, skips); ok {
						curHits := append(rangeHits(t.start, L), restHits...)
						bestScore = sc + (L-1)*3
						bestHits = curHits
						found = true
						break
					}
				}
			}
			if skips < maxSkip {
				if sc, skipHits, ok := chain(startTi, qi, ti+1, skips+1); ok && (!found || sc > bestScore) {
					bestScore = sc
					bestHits = skipHits
					found = true
				}
			}
			return bestScore, bestHits, found
		}

		bestScore := 0
		var bestHits []int
		found := false
		for st := range tokens {
			if tokens[st].text[0] == qw[0] {
				if sc, h, ok := chain(st, 0, st, 0); ok && (!found || sc > bestScore) {
					bestScore = sc
					bestHits = h
					found = true
				}
			}
		}
		if found {
			sub := 0
			if bestHits[0] == tokens[0].start {
				sub = 1
			}
			return matchRank{3, sub, bestScore}, bestHits, true
		}
	}

	// Tier 2: Mid-word substring inside a token.
	for _, t := range tokens {
		if at := strings.Index(t.text, qw); at >= 0 {
			return matchRank{2, 0, 65 - min(t.start+at, 40)}, rangeHits(t.start+at, len(qw)), true
		}
	}

	// Tier 1: Intra-word subsequence / abbreviation inside a single token starting with qw[0].
	if len(qw) >= 2 {
		bestScore := 0
		var bestHits []int
		found := false
		for wi, t := range tokens {
			if t.text[0] != qw[0] || len(t.text) < len(qw) {
				continue
			}
			pos, gaps, prev, match := 0, 0, -1, true
			var h []int
			for i := range len(qw) {
				idx := strings.IndexByte(t.text[pos:], qw[i])
				if idx < 0 {
					match = false
					break
				}
				idx += pos
				if prev >= 0 {
					gaps += idx - prev - 1
				}
				prev = idx
				pos = idx + 1
				h = append(h, t.start+idx)
			}
			if match {
				sc := 55 - gaps*3 - wi
				if !found || sc > bestScore {
					bestScore = sc
					bestHits = h
					found = true
				}
			}
		}
		if found {
			return matchRank{1, 0, bestScore}, bestHits, true
		}
	}

	return matchRank{}, nil, false
}

// matchModel ranks a model against the search words. Each word must fuzzy
// match the model id or the profile name; typing profile and id together
// is an exact match too.
func matchModel(words []string, profile, id string) (rank matchRank, hits []int, ok bool) {
	rank, hits, ok = matchFields(words, id, profile)
	if whole := strings.Join(words, ""); ok && whole != "" && whole == searchKey(profile+id) {
		rank[0] = 1
	}
	return rank, hits, ok
}

// searchWords splits a query into the keys its words match by.
func searchWords(query string) []string {
	var words []string
	for field := range strings.FieldsSeq(query) {
		if word := searchKey(field); word != "" {
			words = append(words, word)
		}
	}
	return words
}

// matchFields ranks a row's fields against the search words, which every
// list screen shares: each word must match some field. The hits are
// the characters of the first field to underline. An empty search matches
// everything equally.
func matchFields(words []string, fields ...string) (rank matchRank, hits []int, ok bool) {
	if len(words) == 0 {
		return matchRank{}, nil, true
	}
	if whole := strings.Join(words, ""); whole != "" && slices.ContainsFunc(fields, func(f string) bool { return whole == searchKey(f) }) {
		rank[0] = 1
	}
	seenHits := map[int]bool{}
	for _, word := range words {
		var best matchRank
		var bestHits []int
		matchedAny := false
		for i, f := range fields {
			r, h, found := matchWord(word, f)
			if !found {
				continue
			}
			adj := matchRank{r[0], r[1], r[2] - i*2}
			if !matchedAny || adj.compare(best) > 0 {
				best = adj
				bestHits = nil
				if i == 0 {
					bestHits = h
				}
				matchedAny = true
			}
		}
		if !matchedAny {
			return matchRank{}, nil, false
		}
		rank[1] += best[0]*4 + best[1]
		rank[2] += best[2]
		for _, idx := range bestHits {
			if !seenHits[idx] {
				seenHits[idx] = true
				hits = append(hits, idx)
			}
		}
	}
	slices.Sort(hits)
	return rank, hits, true
}

// refilter rebuilds the rows from the catalogs and the search text. The
// cursor stays on its row unless reset.
func (m *ModelPickerModel) refilter(reset bool) {
	keep := ""
	if r, ok := m.highlighted(); ok && !reset {
		keep = r.key()
	}
	query := strings.TrimSpace(m.search.Value())
	words := searchWords(query)

	// Rows rank within their profile, and profiles by their best
	// row. Ties, and an empty search, keep the catalog order.
	type scored struct {
		row  modelRow
		rank matchRank
	}
	var groups [][]scored
	var typed []modelRow
	canType := query != "" && !strings.ContainsFunc(query, unicode.IsSpace) && validateModelID(query) == nil
	for _, c := range m.catalogs {
		var group []scored
		for _, model := range c.models {
			if rank, hits, ok := matchModel(words, c.name, model.ID); ok {
				group = append(group, scored{modelRow{profile: c.name, model: model, hits: hits}, rank})
			}
		}
		if len(group) > 0 {
			slices.SortStableFunc(group, func(a, b scored) int { return b.rank.compare(a.rank) })
			groups = append(groups, group)
		}
		// An id has no spaces, so a search of several words offers none.
		if canType && !slices.ContainsFunc(c.models, func(model daemon.Model) bool { return model.ID == query }) {
			typed = append(typed, modelRow{profile: c.name, model: daemon.Model{ID: query}, typed: true})
		}
	}
	slices.SortStableFunc(groups, func(a, b []scored) int { return b[0].rank.compare(a[0].rank) })
	m.rows = nil
	for _, group := range groups {
		for _, s := range group {
			m.rows = append(m.rows, s.row)
		}
	}
	m.rows = append(m.rows, typed...)
	m.cursor = max(0, slices.IndexFunc(m.rows, func(r modelRow) bool { return r.key() == keep }))
}
