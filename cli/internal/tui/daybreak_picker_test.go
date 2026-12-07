// Picker generation/seed/failure races are not deterministic through process
// E2E. These model tests ensure stale or partial reads cannot invent Blue rows.
package tui

import (
	"errors"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
)

func TestBluePickerReadBoundaries(t *testing.T) {
	m := NewModelPickerModel(nil, pickerProfiles, "gpt-5-codex", "codex", "")
	defer m.Close()
	m.SessionID = "session-one"
	supported := []daemon.Model{{ID: "gpt-5-codex", CyberStatus: "supported"}}
	hasBlue := func() bool {
		for _, row := range m.rows {
			if row.cyberAccess != "" {
				return true
			}
		}
		return false
	}
	if hasBlue() {
		t.Fatal("seed offered Blue")
	}
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation - 1, Profile: "codex", Models: supported})
	if hasBlue() {
		t.Fatal("obsolete read offered Blue")
	}
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: supported, Err: errors.New("incomplete page")})
	if hasBlue() {
		t.Fatal("partial failed read offered Blue")
	}
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: supported})
	if !hasBlue() {
		t.Fatal("verified model lost Blue variant")
	}
	m.search.SetValue("daybreak blue")
	m.refilter(true)
	if len(m.rows) != 1 || chosen(t, m).CyberAccess != "daybreak_blue" {
		t.Fatal("Blue alias did not select distinct mode")
	}
	m.search.SetValue("unlisted-id")
	m.refilter(true)
	for i, row := range m.rows {
		if row.typed {
			m.cursor = i
			if chosen(t, m).CyberAccess != "" {
				t.Fatal("manual ID bypassed eligibility")
			}
		}
	}
	m.Close()
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation - 1, Profile: "codex", Models: supported})
	if m.catalog("codex").models[0].CyberStatus != "supported" {
		t.Fatal("closed picker accepted late result")
	}
}

func TestSavedBlueRemainsDistinctWithoutEntitlement(t *testing.T) {
	m := NewModelPickerModel(nil, pickerProfiles, "gpt-5-codex", "codex", "")
	defer m.Close()
	m.SessionID, m.CyberAccess = "session-blue", "daybreak_blue"
	m.SetSize(120, 30)
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{{ID: "gpt-5-codex", CyberStatus: "unknown", CyberDetail: "account offline"}}})
	if !strings.Contains(m.View(), "Daybreak Blue (current)") {
		t.Fatal("saved Blue intent disappeared")
	}
	for _, row := range m.rows {
		if row.cyberAccess != "" {
			t.Fatal("unknown access invented a Blue action")
		}
		if m.tag(row) == "current" {
			t.Fatal("Standard was marked as current Blue")
		}
	}
	m.search.SetValue("daybreak blue")
	m.refilter(true)
	if len(m.rows) != 0 {
		t.Fatal("unknown model gained Blue alias")
	}
	m.search.SetValue("")
	m.refilter(true)
	m, _ = m.Update(modelCatalogLoadedMsg{Generation: m.Generation, Profile: "codex", Models: []daemon.Model{{ID: "gpt-5-codex", CyberStatus: "unsupported", CyberDetail: "ineligible"}}})
	if strings.Contains(m.View(), "ineligible") {
		t.Fatal("ineligible explanation was rendered")
	}
}
