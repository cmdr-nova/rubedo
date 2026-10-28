// Shared fixtures catch client ranking/highlight drift that daemon e2e cannot see.
// Their hit positions are Unicode scalars; the TUI renders UTF-8 byte offsets.
package tui

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func filteredIDs(m PickerModel) []string {
	var ids []string
	for _, item := range m.Filtered {
		ids = append(ids, item.ID)
	}
	return ids
}

func TestPickerFilterIsSubstringPerWordInListedOrder(t *testing.T) {
	items := []PickerItem{
		{ID: "scattered", Label: "yellow elephant hat"},
		{ID: "literal", Label: "yeh"},
		{ID: "detail", Label: "other", Detail: "/work/yeh-notes"},
	}
	m := NewPickerModel("", items, true, "")
	m.SearchInput.SetValue("yeh")
	m.applyFilter()
	if got := filteredIDs(m); !slices.Equal(got, []string{"literal", "detail"}) {
		t.Fatalf("search = %v, want only the literal matches, in listed order", got)
	}
	m.SearchInput.SetValue("OTHER yeh")
	m.applyFilter()
	if got := filteredIDs(m); !slices.Equal(got, []string{"detail"}) {
		t.Fatalf("two words = %v, want only the item containing both", got)
	}
	m.SearchInput.SetValue("")
	m.applyFilter()
	if got := filteredIDs(m); len(got) != 3 {
		t.Fatalf("empty search = %v, want everything", got)
	}
}

func TestSharedSearchFixtures(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "test", "fixtures", "search", "cases.json"))
	if err != nil {
		t.Fatal(err)
	}
	var fixture struct {
		Cases []struct {
			WantHits map[string][]int `json:"want_hits"`
			Name     string           `json:"name"`
			Query    string           `json:"query"`
			Items    []struct {
				ID     string   `json:"id"`
				Fields []string `json:"fields"`
			} `json:"items"`
			Want []string `json:"want"`
		} `json:"cases"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	for _, c := range fixture.Cases {
		t.Run(c.Name, func(t *testing.T) {
			words := searchWords(c.Query)
			type scored struct {
				id   string
				text string
				hits []int
				rank matchRank
			}
			var matched []scored
			for _, item := range c.Items {
				if rank, hits, ok := matchFields(words, item.Fields...); ok {
					matched = append(matched, scored{id: item.ID, text: item.Fields[0], rank: rank, hits: hits})
				}
			}
			slices.SortStableFunc(matched, func(a, b scored) int { return b.rank.compare(a.rank) })
			got := make([]string, len(matched))
			for i, m := range matched {
				got[i] = m.id
			}
			if !slices.Equal(got, c.Want) {
				t.Fatalf("query %q = %v, want %v", c.Query, got, c.Want)
			}
			for id, wantHits := range c.WantHits {
				idx := slices.IndexFunc(matched, func(m scored) bool { return m.id == id })
				if idx < 0 {
					t.Fatalf("expected %q to match %q", id, c.Query)
				}
				var offsets []int
				for at := range matched[idx].text {
					offsets = append(offsets, at)
				}
				wantHits = slices.Clone(wantHits)
				for i, hit := range wantHits {
					wantHits[i] = offsets[hit]
				}
				if !slices.Equal(matched[idx].hits, wantHits) {
					t.Fatalf("hits for %q on %q = %v, want %v", id, c.Query, matched[idx].hits, wantHits)
				}
			}
		})
	}
}
