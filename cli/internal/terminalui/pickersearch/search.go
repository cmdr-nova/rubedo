// Package pickersearch ranks picker rows and locates matches in their labels.
package pickersearch

import (
	"maps"
	"slices"
	"strings"
	"unicode"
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

type tokenChainMatcher struct {
	query   []rune
	tokens  []searchToken
	maxSkip int
}

func (matcher tokenChainMatcher) match(start, queryIndex, tokenIndex, skips int) (int, []int, bool) {
	if queryIndex == len(matcher.query) {
		return 78 - start*2 - skips*8, nil, true
	}
	if tokenIndex >= len(matcher.tokens) {
		return 0, nil, false
	}
	score, hits, ok := matcher.matchTokenPrefix(start, queryIndex, tokenIndex, skips)
	if skips >= matcher.maxSkip {
		return score, hits, ok
	}
	skipScore, skipHits, found := matcher.match(start, queryIndex, tokenIndex+1, skips+1)
	if found && (!ok || skipScore > score) {
		return skipScore, skipHits, true
	}
	return score, hits, ok
}

func (matcher tokenChainMatcher) matchTokenPrefix(start, queryIndex, tokenIndex, skips int) (int, []int, bool) {
	token := matcher.tokens[tokenIndex]
	limit := min(len(token.text), len(matcher.query)-queryIndex)
	for length := limit; length >= 1; length-- {
		if !slices.Equal(token.text[:length], matcher.query[queryIndex:queryIndex+length]) {
			continue
		}
		tailScore, tailHits, found := matcher.match(start, queryIndex+length, tokenIndex+1, skips)
		if found {
			return tailScore + (length-1)*3, append(rangeHits(token.start, length), tailHits...), true
		}
	}
	return 0, nil, false
}

func matchTokenChain(query []rune, rawField string, tokens []searchToken) (Rank, []int, bool) {
	spaceWords := len(strings.Fields(rawField))
	if spaceWords > 2 || len(query) < 2 || len(tokens) < 2 {
		return Rank{}, nil, false
	}
	maxSkip := 0
	if spaceWords == 1 && len(tokens) <= 5 {
		maxSkip = 1
	}
	matcher := tokenChainMatcher{query: query, tokens: tokens, maxSkip: maxSkip}
	var rank Rank
	var hits []int
	ok := false
	for start, token := range tokens {
		if token.text[0] != query[0] {
			continue
		}
		score, candidateHits, found := matcher.match(start, 0, start, 0)
		if found && (!ok || score > rank[2]) {
			rank, hits, ok = Rank{3, 0, score}, candidateHits, true
		}
	}
	if ok && hits[0] == tokens[0].start {
		rank[1] = 1
	}
	return rank, hits, ok
}

func matchTokenSubstring(word string, width int, tokens []searchToken) (Rank, []int, bool) {
	for _, token := range tokens {
		if before, _, found := strings.Cut(string(token.text), word); found {
			start := token.start + len([]rune(before))
			return Rank{2, 0, 65 - min(start, 40)}, rangeHits(start, width), true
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
		best, bestHits, matchedAny := bestWordMatch(word, fields)
		if !matchedAny {
			return Rank{}, nil, false
		}
		rank[1] += best[0]*4 + best[1]
		rank[2] += best[2]
		for _, hit := range bestHits {
			seenHits[hit] = true
		}
	}
	if len(seenHits) != 0 {
		hits = labelOffsets(fields[0], slices.Sorted(maps.Keys(seenHits)))
	}
	return rank, hits, true
}

func bestWordMatch(word string, fields []string) (best Rank, hits []int, matched bool) {
	for i, field := range fields {
		rank, positions, found := matchWord(word, field)
		if !found {
			continue
		}
		rank[2] -= i * 2
		if matched && rank.Compare(best) <= 0 {
			continue
		}
		if i != 0 {
			positions = nil
		}
		best, hits, matched = rank, positions, true
	}
	return best, hits, matched
}

// Convert only the winning label's sorted rune positions. Folding case can
// change UTF-8 widths, so walk the original label once after ranking.
func labelOffsets(label string, hits []int) []int {
	next, position := 0, 0
	for offset := range label {
		if next == len(hits) {
			break
		}
		if hits[next] == position {
			hits[next] = offset
			next++
		}
		position++
	}
	return hits
}
