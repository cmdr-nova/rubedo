package pickersearch

import (
	"encoding/json"
	"os"
	"slices"
	"testing"
)

// The shared corpus expresses highlights as character indices. Go callers
// slice the displayed label at UTF-8 byte offsets.
func TestSharedSearchCases(t *testing.T) {
	var corpus struct {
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
	data, err := os.ReadFile("../../../../apps/albedo/test/fixtures/search/cases.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &corpus); err != nil {
		t.Fatal(err)
	}
	for _, tc := range corpus.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			var matched []string
			ranks := map[string]Rank{}
			words := Words(tc.Query)
			for _, item := range tc.Items {
				rank, hits, ok := Match(words, item.Fields...)
				if !ok {
					continue
				}
				matched = append(matched, item.ID)
				ranks[item.ID] = rank
				if indices, check := tc.WantHits[item.ID]; check {
					var expected []int
					character := 0
					for offset := range item.Fields[0] {
						if slices.Contains(indices, character) {
							expected = append(expected, offset)
						}
						character++
					}
					if !slices.Equal(hits, expected) {
						t.Errorf("%s highlight offsets: got %v, want %v", item.ID, hits, expected)
					}
				}
			}
			slices.SortStableFunc(matched, func(a, b string) int { return ranks[b].Compare(ranks[a]) })
			if !slices.Equal(matched, tc.Want) {
				t.Errorf("ranked matches: got %v, want %v", matched, tc.Want)
			}
		})
	}
}
