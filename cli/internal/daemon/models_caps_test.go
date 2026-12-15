package daemon

import (
	"encoding/json"
	"io"
	"net/http"
	"testing"
)

func TestSetModelCapsPreservesExplicitNullCompactWindow(t *testing.T) {
	cases := []struct {
		name      string
		compactAt int
		wantJSON  string
	}{
		{name: "zero clears window with explicit null", compactAt: 0, wantJSON: `null`},
		{name: "positive sets window", compactAt: 64000, wantJSON: `64000`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var body []byte
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodPatch || r.URL.Path != "/settings/models" {
					t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
					return
				}
				var err error
				body, err = io.ReadAll(r.Body)
				if err != nil {
					t.Error(err)
				}
				w.Header().Set("Content-Type", "application/json")
				models := map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"group":       "models",
					"application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}},
					"resource":    map[string]any{"url": "/settings/models", "etag": `"models-2"`, "value": models},
				})
			})

			compactAt := tc.compactAt
			etag, err := SetModelCaps(t.Context(), conn, ModelCapsRequest{
				Model:     "claude-opus",
				ETag:      `"models-1"`,
				CompactAt: &compactAt,
			})
			if err != nil {
				t.Fatal(err)
			}
			if etag != `"models-2"` {
				t.Fatalf("etag = %q, want %q", etag, `"models-2"`)
			}

			var sent struct {
				CompactAt map[string]json.RawMessage `json:"compact_at"`
			}
			if err := json.Unmarshal(body, &sent); err != nil {
				t.Fatalf("unmarshal patch %s: %v", body, err)
			}
			raw, ok := sent.CompactAt["claude-opus"]
			if !ok {
				t.Fatalf("compact_at missing model key in %s", body)
			}
			if string(raw) != tc.wantJSON {
				t.Fatalf("compact_at[claude-opus] = %s, want %s (full body: %s)", raw, tc.wantJSON, body)
			}
		})
	}
}
