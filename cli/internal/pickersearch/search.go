// Package pickersearch ranks picker rows and locates matches in their labels.
package pickersearch

import (
	"maps"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Key folds case and removes separators for exact comparisons.
func Key(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) || strings.ContainsRune("-_.:/", r) {
			return -1
		}
		return unicode.ToLower(r)
	}, s)
}

// Rank orders search matches, compared element by element: an exact id
// first, then the word-match tier sum, then the positional/compactness score.
type Rank [3]int

func (a Rank) Compare(b Rank) int { return slices.Compare(a[:], b[:]) }

type searchToken struct {
	text  []rune
	start int
}

func rangeHits(start, n int) []int {
	hits := make([]int, n)
	for i := range n {
		hits[i] = start + i
	}
	return hits
}

func matchWord(qw, rawField string) (rank Rank, hits []int, ok bool) {
	q := []rune(qw)
	field := []rune(strings.Map(unicode.ToLower, rawField))
	var offsets []int
	for offset := range rawField {
		offsets = append(offsets, offset)
	}
	defer func() {
		for i, hit := range hits {
			hits[i] = offsets[hit]
		}
	}()
	tokens, folded, foldedHits := tokenizeField(qw, field)
	if len(tokens) == 0 {
		return Rank{}, nil, false
	}

	if slices.Equal(folded[:min(len(folded), len(q))], q) {
		tier := 4
		if len(folded) == len(q) {
			tier = 5
		}
		return Rank{tier, 2, 100}, foldedHits[:len(q)], true
	}
	if r, h, found := matchTokenPrefix(q, tokens); found {
		return r, h, true
	}
	if r, h, found := matchTokenChain(q, rawField, tokens); found {
		return r, h, true
	}
	if r, h, found := matchTokenSubstring(qw, len(q), tokens); found {
		return r, h, true
	}
	return matchTokenSubsequence(q, tokens)
}

func tokenizeField(qw string, field []rune) (tokens []searchToken, folded []rune, foldedHits []int) {
	isToken := func(r rune) bool {
		return unicode.IsLetter(r) || unicode.IsNumber(r) || unicode.IsMark(r) || strings.ContainsRune(qw, r)
	}
	for i := 0; i < len(field); {
		if !isToken(field[i]) {
			i++
			continue
		}
		start := i
		i++
		for i < len(field) && isToken(field[i]) {
			i++
		}
		tokens = append(tokens, searchToken{field[start:i], start})
		folded = append(folded, field[start:i]...)
		foldedHits = append(foldedHits, rangeHits(start, i-start)...)
	}
	return tokens, folded, foldedHits
}

func matchTokenPrefix(q []rune, tokens []searchToken) (Rank, []int, bool) {
	for wi, t := range tokens {
		if slices.Equal(t.text[:min(len(t.text), len(q))], q) {
			sub, score := 1, 85-wi
			if wi == 0 {
				sub = 2
			}
			if len(t.text) == len(q) {
				score += 10
			}
			return Rank{4, sub, score}, rangeHits(t.start, len(q)), true
		}
	}
	return Rank{}, nil, false
}

func matchTokenChain(q []rune, rawField string, tokens []searchToken) (rank Rank, hits []int, ok bool) {
	spaceWords := len(strings.Fields(rawField))
	if spaceWords > 2 || len(q) < 2 || len(tokens) < 2 {
		return Rank{}, nil, false
	}
	maxSkip := 0
	if spaceWords == 1 && len(tokens) <= 5 {
		maxSkip = 1
	}
	var chain func(start, qi, ti, skips int) (int, []int, bool)
	chain = func(start, qi, ti, skips int) (score int, hits []int, ok bool) {
		if qi == len(q) {
			return 78 - start*2 - skips*8, nil, true
		}
		if ti >= len(tokens) {
			return 0, nil, false
		}
		t := tokens[ti]
		for n := min(len(t.text), len(q)-qi); n >= 1; n-- {
			if slices.Equal(t.text[:n], q[qi:qi+n]) {
				if sc, h, found := chain(start, qi+n, ti+1, skips); found {
					score, hits, ok = sc+(n-1)*3, append(rangeHits(t.start, n), h...), true
					break
				}
			}
		}
		if skips < maxSkip {
			if sc, h, found := chain(start, qi, ti+1, skips+1); found && (!ok || sc > score) {
				score, hits, ok = sc, h, true
			}
		}
		return score, hits, ok
	}
	for st, t := range tokens {
		if t.text[0] == q[0] {
			if sc, h, found := chain(st, 0, st, 0); found && (!ok || sc > rank[2]) {
				rank, hits, ok = Rank{3, 0, sc}, h, true
			}
		}
	}
	if ok && hits[0] == tokens[0].start {
		rank[1] = 1
	}
	return rank, hits, ok
}

func matchTokenSubstring(qw string, qLen int, tokens []searchToken) (Rank, []int, bool) {
	for _, t := range tokens {
		if before, _, found := strings.Cut(string(t.text), qw); found {
			start := t.start + utf8.RuneCountInString(before)
			return Rank{2, 0, 65 - min(start, 40)}, rangeHits(start, qLen), true
		}
	}
	return Rank{}, nil, false
}

func matchTokenSubsequence(q []rune, tokens []searchToken) (rank Rank, hits []int, ok bool) {
	if len(q) < 2 {
		return Rank{}, nil, false
	}
	for wi, t := range tokens {
		if t.text[0] != q[0] || len(t.text) < len(q) {
			continue
		}
		pos := 0
		var h []int
		for _, r := range q {
			at := slices.Index(t.text[pos:], r)
			if at < 0 {
				break
			}
			pos += at + 1
			h = append(h, t.start+pos-1)
		}
		if len(h) != len(q) {
			continue
		}
		if sc := 55 - (pos-len(q))*3 - wi; !ok || sc > rank[2] {
			rank, hits, ok = Rank{1, 0, sc}, h, true
		}
	}
	return rank, hits, ok
}

// Words splits a query into the keys its words match by.
func Words(query string) []string {
	var words []string
	for field := range strings.FieldsSeq(query) {
		if word := Key(field); word != "" {
			words = append(words, word)
		}
	}
	return words
}

// Match ranks a row's fields against the search words, which every
// list screen shares: each word must match some field. The hits are
// UTF-8 byte offsets in the first field to underline. An empty search matches
// everything equally.
func Match(words []string, fields ...string) (rank Rank, hits []int, ok bool) {
	if len(words) == 0 {
		return Rank{}, nil, true
	}
	if whole := strings.Join(words, ""); whole != "" && slices.ContainsFunc(fields, func(f string) bool { return whole == Key(f) }) {
		rank[0] = 1
	}
	seenHits := map[int]bool{}
	for _, word := range words {
		var best Rank
		var bestHits []int
		matchedAny := false
		for i, f := range fields {
			r, h, found := matchWord(word, f)
			if !found {
				continue
			}
			r[2] -= i * 2
			if i != 0 {
				h = nil
			}
			if !matchedAny || r.Compare(best) > 0 {
				best, bestHits, matchedAny = r, h, true
			}
		}
		if !matchedAny {
			return Rank{}, nil, false
		}
		rank[1] += best[0]*4 + best[1]
		rank[2] += best[2]
		for _, hit := range bestHits {
			seenHits[hit] = true
		}
	}
	return rank, slices.Sorted(maps.Keys(seenHits)), true
}
