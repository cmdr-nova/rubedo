package app

import (
	"slices"
	"testing"

	"albedo/cli/internal/daemon"
)

func TestSessionScopedLevelsReplaceTheProfileCatalogue(t *testing.T) {
	settings := ACPSettings{
		Models:  []string{"github-copilot/gemini-4-hydrogen"},
		Model:   "github-copilot/gemini-4-hydrogen",
		Efforts: map[string][]string{"github-copilot/gemini-4-hydrogen": {"low", "high"}},
		Windows: map[string][]int{},
	}
	settings = scopedTo(settings, daemon.Model{ID: "gemini-4-hydrogen", Efforts: []string{"low", "medium", "high"}, Context: 100000, MaxContext: 200000})
	levels := settings.Efforts["github-copilot/gemini-4-hydrogen"]
	if !slices.Equal(levels, []string{"low", "medium", "high"}) {
		t.Fatalf("session levels: %v", levels)
	}
	if windows := settings.Windows["github-copilot/gemini-4-hydrogen"]; !slices.Equal(windows, []int{50_000, 100_000}) {
		t.Fatalf("session windows: %v", windows)
	}

	settings = scopedTo(settings, daemon.Model{Context: 100_000, MaxContext: 1_000_000, Raised: true})
	if windows := settings.Windows["github-copilot/gemini-4-hydrogen"]; !slices.Equal(windows, []int{50_000, 100_000, 250_000, 500_000, 750_000, 1_000_000}) {
		t.Fatalf("raised windows: %v", windows)
	}

	settings = scopedTo(settings, daemon.Model{Context: 100_000, CompactAt: 60_000})
	if windows := settings.Windows["github-copilot/gemini-4-hydrogen"]; !slices.Equal(windows, []int{50_000}) {
		t.Fatalf("compacted windows: %v", windows)
	}
}

func TestAnEmptySessionCatalogueKeepsTheProfileOne(t *testing.T) {
	profile := []string{"low", "high"}
	settings := ACPSettings{
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": profile},
		Windows: map[string][]int{"a/a": {1000}},
	}
	settings = scopedTo(settings, daemon.Model{ID: "a"})
	if !slices.Equal(settings.Efforts["a/a"], profile) {
		t.Fatalf("an empty session catalogue erased the profile: %+v", settings)
	}
}

func TestARenamedProfileStillFindsTheModelLevels(t *testing.T) {
	settings := ACPSettings{
		Model:   "old-name/deepseek",
		Efforts: map[string][]string{"opencode-go/deepseek": {"low", "high"}},
	}
	if levels := settings.EffortLevels(); !slices.Equal(levels, []string{"low", "high"}) {
		t.Fatalf("a renamed profile lost its levels: %v", levels)
	}
	settings.Efforts["elsewhere/deepseek"] = []string{"max"}
	if levels := settings.EffortLevels(); levels != nil {
		t.Fatalf("an ambiguous model id guessed a profile: %v", levels)
	}
	settings.Efforts["old-name/deepseek"] = []string{"low"}
	if levels := settings.EffortLevels(); !slices.Equal(levels, []string{"low"}) {
		t.Fatalf("the session's own key lost to a fallback: %v", levels)
	}
}

func TestARenamedProfileStillFindsTheModelWindows(t *testing.T) {
	settings := ACPSettings{
		Model:   "old-name/deepseek",
		Windows: map[string][]int{"opencode-go/deepseek": {100000, 200000}},
	}
	if windows := settings.WindowLevels(); !slices.Equal(windows, []int{100000, 200000}) {
		t.Fatalf("a renamed profile lost its windows: %v", windows)
	}
	settings.Windows["elsewhere/deepseek"] = []int{500000}
	if windows := settings.WindowLevels(); windows != nil {
		t.Fatalf("an ambiguous model id guessed a profile: %v", windows)
	}
}
