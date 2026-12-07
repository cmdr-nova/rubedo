package tui

import (
	"slices"
	"strings"
	"unicode"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/pickersearch"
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

// matchModel ranks a model against the search words. Each word must fuzzy
// match the model's name, id or profile name; typing profile and id together
// is an exact match too.
func matchModel(words []string, profile string, model daemon.Model) (rank pickersearch.Rank, hits []int, ok bool) {
	rank, hits, ok = pickersearch.Match(words, modelLabel(model), model.ID, profile, model.Label)
	if whole := strings.Join(words, ""); ok && whole != "" && whole == pickersearch.Key(profile+model.ID) {
		rank[0] = 1
	}
	return rank, hits, ok
}

// refilter rebuilds the rows from the catalogs and the search text. The
// cursor stays on its row unless reset.
func (m *ModelPickerModel) refilter(reset bool) {
	keep := ""
	if r, ok := m.highlighted(); ok && !reset {
		keep = r.key()
	}
	query := strings.TrimSpace(m.search.Value())
	words := pickersearch.Words(query)

	// Rows rank within their profile, and profiles by their best
	// row. Ties, and an empty search, keep the catalog order.
	type scored struct {
		row  modelRow
		rank pickersearch.Rank
	}
	var groups [][]scored
	var typed []modelRow
	canType := query != "" && !strings.ContainsFunc(query, unicode.IsSpace) && validateModelID(query) == nil
	for _, c := range m.catalogs {
		var group []scored
		for _, model := range c.models {
			if rank, hits, ok := matchModel(words, c.name, model); ok {
				group = append(group, scored{modelRow{profile: c.name, model: model, hits: hits}, rank})
			}
			if !c.loading && !c.failed && model.CyberStatus == "supported" {
				if rank, hits, ok := pickersearch.Match(words, modelLabel(model), model.ID, c.name, "Daybreak Blue", model.Label); ok {
					group = append(group, scored{modelRow{profile: c.name, model: model, hits: hits, cyberAccess: "daybreak_blue"}, rank})
				}
			}
		}
		if len(group) > 0 {
			slices.SortStableFunc(group, func(a, b scored) int { return b.rank.Compare(a.rank) })
			groups = append(groups, group)
		}
		// An id has no spaces, so a search of several words offers none.
		if canType && !slices.ContainsFunc(c.models, func(model daemon.Model) bool { return model.ID == query }) {
			typed = append(typed, modelRow{profile: c.name, model: daemon.Model{ID: query}, typed: true})
		}
	}
	slices.SortStableFunc(groups, func(a, b []scored) int { return b[0].rank.Compare(a[0].rank) })
	m.rows = nil
	for _, group := range groups {
		for _, s := range group {
			m.rows = append(m.rows, s.row)
		}
	}
	m.rows = append(m.rows, typed...)
	m.cursor = max(0, slices.IndexFunc(m.rows, func(r modelRow) bool { return r.key() == keep }))
}
