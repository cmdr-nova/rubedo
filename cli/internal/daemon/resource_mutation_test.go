// Conditional mutations must retain the observed ETag and never retry conflicts.
// A controlled peer records delivery and returns conflicts deterministically.
package daemon

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"sync/atomic"
	"testing"
)

func TestConditionalMutationUsesObservedValidatorAndNeverRetriesConflict(t *testing.T) {
	var requests atomic.Int32
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.Method != http.MethodPatch || r.URL.String() != "/sessions/s/configuration" || r.Header.Get("If-Match") != "\"seen\"" || r.Header.Get("Content-Type") != "application/merge-patch+json" {
			t.Errorf("wrong conditional mutation: %s %s %v", r.Method, r.URL, r.Header)
		}
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":412,"code":"precondition_failed","detail":"Refresh first"}`)
	})
	if _, err := RenameSession(t.Context(), conn, "s", "name", ""); err == nil || requests.Load() != 0 {
		t.Fatal("unobserved mutation dispatched")
	}
	if _, err := RenameSession(t.Context(), conn, "s", "name", "\"seen\""); err == nil || requests.Load() != 1 {
		t.Fatalf("conditional conflict retried: %v count=%d", err, requests.Load())
	}
}

func TestConfigurationEditsConsumeNarrowResponseWithoutAnotherRead(t *testing.T) {
	for _, name := range []string{"rename", "effort", "window", "acp-window"} {
		t.Run(name, func(t *testing.T) {
			var requests []string
			configuration := canonicalSession("s", generationA, 0)["configuration_resource"].(map[string]any)
			configuration["etag"] = `"seen"`
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				requests = append(requests, r.Method)
				if r.URL.Path != "/sessions/s/configuration" {
					t.Errorf("unexpected resource %s", r.URL)
				}
				w.Header().Set("ETag", `"seen"`)
				if r.Method == http.MethodGet {
					_ = json.NewEncoder(w).Encode(configuration["value"])
					return
				}
				if r.Method != http.MethodPatch || r.Header.Get("If-Match") != `"seen"` {
					t.Errorf("unexpected edit %s %v", r.Method, r.Header)
				}
				configuration["etag"] = `"saved"`
				_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": true}})
			})
			var saved SessionConfiguration
			var err error
			switch name {
			case "rename":
				saved, err = RenameSession(t.Context(), conn, "s", "new name", `"seen"`)
			case "effort":
				saved, err = PatchSessionEffort(t.Context(), conn, "s", "high", "")
			case "window":
				saved, err = SetContextWindow(t.Context(), conn, "s", `"seen"`, new(int64(10000)))
			case "acp-window":
				saved, err = PatchSessionContextWindow(t.Context(), conn, "s", new(10000), "")
			}
			if err != nil {
				t.Fatal(err)
			}
			want := []string{"PATCH"}
			if name == "effort" || name == "acp-window" {
				want = []string{"GET", "PATCH"}
			}
			if !slices.Equal(requests, want) || saved.ETag != `"saved"` || saved.Application == nil || !saved.Application.NeedsReload {
				t.Fatalf("requests=%v configuration=%+v", requests, saved)
			}
		})
	}
}
