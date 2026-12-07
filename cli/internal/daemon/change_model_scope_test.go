// Changing a session's model touches the provider defaults only when the
// person asks to save them, and then only the chosen profile's model and
// reasoning: the profile new sessions start on stays where it was.
package daemon

import (
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"slices"
	"sync"
	"testing"

	"albedo/cli/internal/property"
	"albedo/cli/internal/testwire"

	"pgregory.net/rapid"
)

type changeModelRequest struct {
	path string
	body map[string]any
}

func TestChangeModelSavesOnlyTheChosenProfileAndOnlyWhenAsked(t *testing.T) {
	var mu sync.Mutex
	var seen []changeModelRequest
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		mu.Lock()
		seen = append(seen, changeModelRequest{path: r.URL.Path, body: body})
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPatch && r.URL.Path == "/sessions/s/configuration":
			resource := testwire.Session("s", testwire.GenerationA, 0)["configuration_resource"].(map[string]any)
			value := maps.Clone(resource["value"].(map[string]any))
			maps.Copy(value, map[string]any{"provider_profile": body["provider_profile"], "model": body["model"], "effort": body["effort"]})
			resource["value"], resource["etag"] = value, `"saved"`
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": resource, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			_ = json.NewEncoder(w).Encode(testwire.SettingsChange("providers", map[string]any{"default_profile": "work", "profiles": map[string]any{}}))
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			http.NotFound(w, r)
		}
	})
	property.Check(t, func(rt *rapid.T) {
		provider := rapid.SampledFrom([]string{"work", "home"}).Draw(rt, "provider")
		model := rapid.SampledFrom([]string{"o3", "o3-mini"}).Draw(rt, "model")
		effort := rapid.SampledFrom([]string{"low", "high", "inherit"}).Draw(rt, "effort")
		makeDefault := rapid.Bool().Draw(rt, "make default")
		mu.Lock()
		seen = nil
		mu.Unlock()
		if _, err := ChangeModel(t.Context(), conn, "s", ModelChangeRequest{Model: model, Provider: provider, Effort: effort, ETag: `"seen"`, DefaultETag: `"providers-a"`, MakeDefault: makeDefault}); err != nil {
			rt.Fatal(err)
		}
		mu.Lock()
		requests := slices.Clone(seen)
		mu.Unlock()
		saves := slices.DeleteFunc(slices.Clone(requests), func(r changeModelRequest) bool { return r.path != "/settings/providers" })
		if !makeDefault {
			if len(saves) != 0 {
				rt.Fatalf("a session change saved the provider defaults: %+v", saves)
			}
			return
		}
		if len(saves) != 1 {
			rt.Fatalf("saving defaults sent %d provider patches", len(saves))
		}
		patch := saves[0].body
		if _, ok := patch["default_profile"]; ok || len(patch) != 1 {
			rt.Fatalf("saving a profile's model changed more than its profiles: %v", patch)
		}
		profiles, _ := patch["profiles"].(map[string]any)
		profile, _ := profiles[provider].(map[string]any)
		if len(profiles) != 1 || profile == nil || profile["model"] != model {
			rt.Fatalf("profile patch %v does not save %s on %s alone", profiles, model, provider)
		}
		if got, ok := profile["effort"]; effort == "inherit" && ok || effort != "inherit" && got != effort {
			rt.Fatalf("effort %s saved as %v (present %v)", effort, got, ok)
		}
	})
}
