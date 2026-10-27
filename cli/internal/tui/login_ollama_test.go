// /login finds a draft's row by its extension alone, so rows that share one
// (Ollama Cloud and OpenAI-compatible both make openai profiles) must agree on
// every question that lookup decides, or one row's answers apply to every
// profile of the other; a walk through any single row cannot notice. A
// default protocol must stay a choice for the same reason.
package tui

import "testing"

func TestLoginRowsSharingAnExtensionAskTheSameQuestions(t *testing.T) {
	first := map[string]customProvider{}
	for _, p := range customProviders {
		seen, ok := first[p.Extension]
		if !ok {
			first[p.Extension] = p
			continue
		}
		if seen.FixedProtocol != p.FixedProtocol || seen.FixedEndpoint != p.FixedEndpoint || seen.Scoped != p.Scoped || seen.Optional != p.Optional {
			t.Errorf("%s and %s both make %s profiles but ask different questions", seen.ID, p.ID, p.Extension)
		}
	}
}

func TestLoginDefaultProtocolIsPreselectedAndStillAChoice(t *testing.T) {
	m, patches := loginWithDaemon(t)
	m, _ = m.Update(PickerSelectMsg{ID: "add-ollama"})
	m.TextInput.SetValue("ollama-cloud")
	m, _ = pressEnter(m)
	m, _ = pressEnter(m)
	m, _ = m.Update(PickerSelectMsg{ID: anotherAccount})
	m.TextInput.SetValue("test-key")
	m, cmd := pressEnter(m)
	m, _ = m.Update(cmd())
	if item, ok := m.ProtocolPicker.Highlighted(); m.Step != StepProtocol || !ok || item.ID != "chat_completions" {
		t.Fatalf("the row asked %v with %+v highlighted, want the protocol picker on chat_completions", m.Step, item)
	}
	m, _ = m.Update(PickerSelectMsg{ID: "responses"})
	m, _ = m.Update(loginModelsLoadedMsg{Models: []string{"gpt-oss:120b"}, Gen: m.Generation})
	_, cmd = m.Update(PickerSelectMsg{ID: "model:gpt-oss:120b"})
	cmd()
	profile, _ := (<-patches).body["profiles"].(map[string]any)["ollama-cloud"].(map[string]any)
	if profile["protocol"] != "responses" || profile["endpoint"] != "https://ollama.com/v1" {
		t.Fatalf("saved %v, want responses at ollama.com/v1", profile)
	}
}
