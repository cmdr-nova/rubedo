package daemon

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"testing"
)

// liveOutputDaemon answers configuration reads and edits, holding the
// session's live_output, and ui settings reads and edits, holding the shared
// one, which a nil leaves out. It records each request as method, path and body.
func liveOutputDaemon(t *testing.T, session, shared any) (*Connection, *[]string) {
	t.Helper()
	var requests []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		requests = append(requests, r.Method+" "+r.URL.Path+" "+string(body))
		ui := map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}}
		if shared != nil {
			ui["live_output"] = shared
		}
		configuration := canonicalConfig("s")
		configuration["value"].(map[string]any)["live_output"] = session
		switch {
		case r.URL.Path == "/settings/ui" && r.Method == http.MethodGet:
			w.Header().Set("ETag", `"ui-a"`)
			_ = json.NewEncoder(w).Encode(ui)
		case r.URL.Path == "/settings/ui":
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			ui["live_output"], shared = patch["live_output"], patch["live_output"]
			_ = json.NewEncoder(w).Encode(map[string]any{"group": "ui", "resource": map[string]any{"url": "/settings/ui", "etag": `"ui-b"`, "value": ui}, "application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}}})
		case r.Method == http.MethodGet:
			w.Header().Set("ETag", configuration["etag"].(string))
			_ = json.NewEncoder(w).Encode(configuration["value"])
		default:
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			session = patch["live_output"]
			configuration["value"].(map[string]any)["live_output"] = session
			configuration["etag"] = `"revision-b"`
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		}
	})
	return conn, &requests
}

func TestSelectLiveOutputSavesTheSessionChoice(t *testing.T) {
	for _, tc := range []struct {
		choice, message string
		want            []string
	}{
		{"off", "live output: off (this session)", []string{`PATCH /sessions/s/configuration {"live_output":"off"}`}},
		{" Stream ", "live output: stream (this session)", []string{`PATCH /sessions/s/configuration {"live_output":"stream"}`}},
		{"default", "live output: stream (default)", []string{`PATCH /sessions/s/configuration {"live_output":null}`, "GET /settings/ui "}},
	} {
		t.Run(tc.choice, func(t *testing.T) {
			conn, requests := liveOutputDaemon(t, "capped", "stream")
			result, err := SelectLiveOutput(t.Context(), conn, Session{ID: "s", ETag: `"revision-a"`}, tc.choice)
			if err != nil {
				t.Fatal(err)
			}
			if !slices.Equal(*requests, tc.want) || result.Message() != tc.message || result.ETag != `"revision-b"` {
				t.Fatalf("requests=%q result=%+v message=%q", *requests, result, result.Message())
			}
		})
	}
}

func TestSelectLiveOutputRefusesAnUnknownModeWithoutARequest(t *testing.T) {
	conn, requests := liveOutputDaemon(t, nil, "capped")
	if _, err := SelectLiveOutput(t.Context(), conn, Session{ID: "s", ETag: `"revision-a"`}, "fast"); err == nil || len(*requests) != 0 {
		t.Fatalf("err=%v requests=%q", err, *requests)
	}
}

func TestReadLiveOutputNamesWhoChose(t *testing.T) {
	for _, tc := range []struct {
		name    string
		session any
		message string
		reads   int
	}{
		{"own", "off", "live output: off (this session)", 1},
		{"default", nil, "live output: capped (default)", 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			conn, requests := liveOutputDaemon(t, tc.session, "capped")
			result, err := ReadLiveOutput(t.Context(), conn, Session{ID: "s"})
			if err != nil {
				t.Fatal(err)
			}
			if result.Message() != tc.message || len(*requests) != tc.reads {
				t.Fatalf("message=%q requests=%q", result.Message(), *requests)
			}
		})
	}
}

func TestPatchUISavesTheSharedLiveOutput(t *testing.T) {
	conn, requests := liveOutputDaemon(t, nil, "capped")
	mode := "off"
	saved, err := PatchUI(t.Context(), conn, UIPreferencesPatch{LiveOutput: &mode, ETag: `"ui-a"`})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{`PATCH /settings/ui {"live_output":"off"}`}
	if !slices.Equal(*requests, want) || saved.LiveOutput != "off" || saved.ETag != `"ui-b"` {
		t.Fatalf("requests=%q saved=%+v", *requests, saved)
	}
}

func TestUIPreferencesReadCappedWhileNothingChose(t *testing.T) {
	conn, _ := liveOutputDaemon(t, nil, nil)
	ui, err := GetUI(t.Context(), conn)
	if err != nil || ui.LiveOutput != DefaultLiveOutput {
		t.Fatalf("ui=%+v err=%v", ui, err)
	}
}
