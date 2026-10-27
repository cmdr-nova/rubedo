// Bedrock's two API rows share one extension and the same credential questions.
// These fixtures draw the chooser and drive saves against a fake HTTP daemon;
// no provider, credentials, browser, or real daemon is used.
package tui

import (
	"albedo/cli/internal/config"
	"slices"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

func init() {
	registerShots("login",
		shotState{"bedrock-messages-row", loginShot(func(m *LoginModel) { focusLoginRow(m, "add-bedrock") })},
		shotState{"bedrock-converse-row", loginShot(func(m *LoginModel) { focusLoginRow(m, "add-bedrock-converse") })},
		shotState{"bedrock-converse-name", loginShot(nil, PickerSelectMsg{ID: "add-bedrock-converse"})},
		shotState{"bedrock-converse-endpoint", loginShot(func(m *LoginModel) {
			p, _ := customProviderByID("add-bedrock-converse")
			m.startCustomProvider(p)
			m.askEndpoint()
		})},
	)
}

func TestLoginBedrockRowsSelectTheirOwnAPI(t *testing.T) {
	for _, tc := range []struct{ id, api, name string }{
		{"add-bedrock", "", "bedrock"},
		{"add-bedrock-converse", "converse", "bedrock-converse"},
	} {
		t.Run(tc.id, func(t *testing.T) {
			m, patches := loginWithDaemon(t)
			m, _ = m.Update(PickerSelectMsg{ID: tc.id})
			if m.Step != StepName || m.Draft.API != tc.api || m.TextInput.Placeholder != tc.name {
				t.Fatalf("wrong row draft: step %v, %+v", m.Step, m.Draft)
			}
			m.TextInput.SetValue(tc.name)
			m, _ = pressEnter(m)
			if m.Step != StepBaseURL || m.TextInput.Placeholder != "blank: your AWS region" {
				t.Fatalf("wrong endpoint question: step %v, placeholder %q", m.Step, m.TextInput.Placeholder)
			}
			m, _ = pressEnter(m)
			if m.Step != StepAPIKey || m.TextInput.Placeholder != "blank: your AWS credentials" {
				t.Fatalf("wrong key question: step %v, placeholder %q", m.Step, m.TextInput.Placeholder)
			}
			m, _ = pressEnter(m)
			if m.Step != StepModels || m.Draft.Protocol != "chat_completions" {
				t.Fatalf("API selection changed replay protocol or asked an API picker: step %v, %+v", m.Step, m.Draft)
			}
			m, _ = m.Update(loginModelsLoadedMsg{Models: []string{"amazon.nova-pro-v1:0"}, Gen: m.Generation})
			m, cmd := m.Update(PickerSelectMsg{ID: "model:amazon.nova-pro-v1:0"})
			if m.Step != StepSaving || cmd == nil {
				t.Fatalf("model choice did not save: step %v", m.Step)
			}
			cmd()
			patch := <-patches
			profile := patch.body["profiles"].(map[string]any)[tc.name].(map[string]any)
			if profile["extension"] != "bedrock" || profile["protocol"] != "chat_completions" || profile["endpoint"] != nil {
				t.Fatalf("wrong provider patch: %v", patch.body)
			}
			if tc.api == "" {
				if api, present := profile["api"]; present && api != nil && api != "" {
					t.Fatalf("existing Bedrock row changed API default: %v", profile)
				}
			} else if profile["api"] != tc.api {
				t.Fatalf("Converse API was lost: %v", profile)
			}
			if patch.body["default_profile"] != tc.name || patch.ifMatch != `"providers-1"` {
				t.Fatalf("save did not select new profile under observed validator: %v", patch)
			}
		})
	}
}

func TestLoginEditPreservesBedrockAPI(t *testing.T) {
	for _, api := range []string{"", "messages", "converse"} {
		t.Run(api, func(t *testing.T) {
			m, patches := loginWithDaemon(t)
			m.Profiles.Providers["aws-work"] = config.Settings{Extension: "bedrock", API: api,
				Model: "old-model", Protocol: "chat_completions", HasKey: true}
			m.buildChoosePicker()
			focusLoginRow(&m, "use:aws-work")
			m, _ = pressCtrl(m, 'e')
			if !m.Editing || m.Step != StepBaseURL || m.Draft.API != api {
				t.Fatalf("edit changed API: step %v, %+v", m.Step, m.Draft)
			}
			m, _ = pressEnter(m)
			m, _ = pressEnter(m)
			m, _ = m.Update(loginModelsLoadedMsg{Models: []string{"new-model"}, Gen: m.Generation})
			_, cmd := m.Update(PickerSelectMsg{ID: "model:new-model"})
			if cmd == nil {
				t.Fatal("edit did not save")
			}
			cmd()
			patch := <-patches
			if _, changed := patch.body["default_profile"]; changed {
				t.Fatalf("edit changed default: %v", patch.body)
			}
			profile := patch.body["profiles"].(map[string]any)["aws-work"].(map[string]any)
			if profile["model"] != "new-model" || profile["extension"] != "bedrock" || profile["protocol"] != "chat_completions" {
				t.Fatalf("edit sent wrong profile: %v", profile)
			}
			if api != "" && profile["api"] != api {
				t.Fatalf("edit lost API %q: %v", api, profile)
			}
			if _, changed := profile["api_key"]; changed {
				t.Fatalf("blank edit replaced saved key: %v", profile)
			}
		})
	}
}

func TestLoginBedrockConverseRowShowsAPIWithoutChangingCommonFlags(t *testing.T) {
	messages, ok := customProviderByID("add-bedrock")
	if !ok {
		t.Fatal("existing Bedrock row missing")
	}
	converse, ok := customProviderByID("add-bedrock-converse")
	if !ok {
		t.Fatal("Converse row missing")
	}
	if messages.Label != "Amazon Bedrock" || messages.FixedAPI != "" || messages.FixedProtocol != converse.FixedProtocol || messages.Optional != converse.Optional || messages.FixedEndpoint != converse.FixedEndpoint || messages.Scoped != converse.Scoped {
		t.Fatalf("shared Bedrock flags or legacy row changed: messages %+v, converse %+v", messages, converse)
	}
	if !slices.Contains(converse.facts(), loginFact{"api", "converse"}) {
		t.Fatal("Converse row does not state its API")
	}
	for _, size := range shotSizes {
		m := loginModel(size.width, size.height)
		focusLoginRow(&m, "add-bedrock-converse")
		view := ansi.Strip(m.View())
		if !strings.Contains(view, "Amazon Bedrock Converse") || !strings.Contains(view, "converse") {
			t.Fatalf("Converse row is not visible at %s:\n%s", size.name, view)
		}
	}
}
