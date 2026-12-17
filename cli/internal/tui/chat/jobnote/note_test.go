package jobnote

import (
	"encoding/json"
	"os"
	"testing"
)

// The web client summarizes the same notes (web/scripts/tests/runtime/job-note.test.mjs), so
// both read their cases from one file.
func TestCompactJobNoteSharedCases(t *testing.T) {
	var corpus struct {
		Cases []struct {
			Name string  `json:"name"`
			Text string  `json:"text"`
			Want *string `json:"want"`
		} `json:"cases"`
	}
	data, err := os.ReadFile("../../../../../apps/albedo/test/fixtures/job-notes/cases.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &corpus); err != nil {
		t.Fatal(err)
	}
	for _, tc := range corpus.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			got, ok := Compact(tc.Text)
			if tc.Want == nil {
				if ok {
					t.Fatalf("summarized %q as %q", tc.Text, got)
				}
				return
			}
			if !ok || got != *tc.Want {
				t.Fatalf("got %q (%v), want %q", got, ok, *tc.Want)
			}
		})
	}
}
