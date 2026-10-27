// First-login selection is keyboard state after the daemon's initial auth read.
// Existing flow fixtures start with saved profiles, so they miss the empty-home
// branch. This loopback peer lists no accounts and never authenticates or saves.
package tui

import (
	"albedo/cli/internal/config"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func firstLoginFixture(t *testing.T, hint string) (LoginModel, tea.Cmd) {
	t.Helper()
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/auth" {
			t.Errorf("first login unexpectedly requested %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"providers":[],"accounts":[]}`)
	})
	m := NewLoginModel(conn, hint, nil)
	m.Width, m.Height = 120, 30
	profiles := config.Profiles{Providers: map[string]config.Settings{}, ETag: `"empty-providers"`}
	msg := m.initWithProfiles(profiles)()
	return m.Update(msg)
}

func TestFirstLoginOffersAllCustomProvidersBeforeNaming(t *testing.T) {
	m, cmd := firstLoginFixture(t, "")
	if m.Step != StepChoose || cmd == nil || m.Hint != "" || m.Error != "" {
		t.Fatalf("empty startup skipped provider choice: step=%v hint=%q error=%q", m.Step, m.Hint, m.Error)
	}
	for _, provider := range customProviders {
		if !slices.Contains(pickerIDs(m.ChoosePicker), provider.ID) {
			t.Fatalf("first login hides %s", provider.ID)
		}
	}
	if view := ansi.Strip(m.View()); !strings.Contains(view, "new profile") {
		t.Fatalf("first login does not draw the provider list:\n%s", view)
	}
	// Real picker keys, not a fabricated PickerSelectMsg, select Converse.
	for _, r := range "Amazon Bedrock Converse" {
		m, _ = m.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	item, ok := m.ChoosePicker.Highlighted()
	if !ok || item.ID != "add-bedrock-converse" {
		t.Fatalf("Converse is not selectable on first login: %+v", item)
	}
	_, selected := pressEnter(m)
	if selected == nil {
		t.Fatal("enter did not select a provider")
	}
	m, _ = m.Update(selected())
	if m.Step != StepName || m.Draft.Extension != "bedrock" || m.Draft.API != "converse" {
		t.Fatalf("first provider selection lost its type: step=%v draft=%+v", m.Step, m.Draft)
	}
}

func TestFirstLoginExplicitUnknownHintKeepsCompatibleEndpointFlow(t *testing.T) {
	m, cmd := firstLoginFixture(t, "my-compatible-profile")
	if m.Step != StepBaseURL || cmd == nil || m.Name != "my-compatible-profile" || m.Draft.Extension != "openai" || m.Hint != "" {
		t.Fatalf("explicit hint changed: step=%v name=%q draft=%+v", m.Step, m.Name, m.Draft)
	}
}

func TestFirstLoginReadFailureAndStaleReadDoNotInventNameFlow(t *testing.T) {
	m, _ := firstLoginFixture(t, "")
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Err: fmt.Errorf("fixture auth read failed")})
	if m.Step != StepChoose || m.Error != "fixture auth read failed" {
		t.Fatalf("failed auth read bypassed chooser or hid error: step=%v error=%q", m.Step, m.Error)
	}
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation - 1})
	if m.Step != StepChoose || m.Error != "fixture auth read failed" {
		t.Fatal("stale read changed the current screen")
	}
}
