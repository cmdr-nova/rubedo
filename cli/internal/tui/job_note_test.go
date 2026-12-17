package tui

import (
	"encoding/json"
	"os"
	"strings"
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
	data, err := os.ReadFile("../../../apps/albedo/test/fixtures/job-notes/cases.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &corpus); err != nil {
		t.Fatal(err)
	}
	for _, tc := range corpus.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			got, ok := compactJobNote(tc.Text)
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

// A summarized note folds to one row and opens to its full text.
func TestJobNoteFoldsAndOpens(t *testing.T) {
	entry := HistoryEntry{Kind: EntryNote, Text: "job finished (exit_code=1, ran 4.2s): /usr/bin/cargo test --workspace --no-fail-fast", Timestamp: 7}
	renderer := TranscriptRenderer{}
	folded := stripPrivateMarks(renderer.RenderEntry(entry, DisplayFlags{}, 100))
	if strings.Contains(folded, "\n") || !strings.Contains(folded, "cargo test --workspace --no-fail-fast · exit 1 · 4.2s") || strings.Contains(folded, "/usr/bin") {
		t.Fatalf("folded note: %q", folded)
	}
	if act, ok := actionOf(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !ok || act != (rowAction{verbMore, entryKey(entry)}) {
		t.Fatalf("folded note has no fold action: %v %v", act, ok)
	}
	renderer.Open = map[string]bool{entryKey(entry): true}
	if opened := stripPrivateMarks(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !strings.Contains(opened, "exit_code=1") || !strings.Contains(opened, "/usr/bin/cargo") {
		t.Fatalf("opened note: %q", opened)
	}
}
