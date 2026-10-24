// Controlled failures and stale deliveries cannot be produced deterministically
// by the healthy daemon, so these tests isolate the UI state transition.
package tui

import (
	"albedo/cli/internal/testwire"
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"testing"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
)

func TestModelChangeFailureDoesNotApplySelection(t *testing.T) {
	for _, status := range []int{http.StatusBadRequest, http.StatusOK} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			requests := 0
			conn := commandTestConnection(t, func(w http.ResponseWriter, _ *http.Request) {
				requests++
				w.WriteHeader(status)
				_, _ = w.Write([]byte(`{}`))
			})
			session := &daemon.Session{ID: "session", Model: "old", Provider: "provider", Effort: "low", ETag: "\"session-a\""}
			app := NewAppModel(conn, Bootstrap{Settings: daemon.Settings{Profiles: config.Profiles{ETag: "\"providers-a\"", Providers: map[string]config.Settings{"provider": {Protocol: "responses"}}}}}, session, "", false, nil)
			t.Cleanup(app.Chat.Close)
			app.State, app.ModelPicker.Saving, app.ModelGen = AppStateModelPicker, true, 1
			msg := app.changeModelCmd("requested", "provider", "", app.ModelGen)().(modelChangedMsg)
			updated, cmd := app.Update(msg)
			app = updated.(*AppModel)
			if msg.Err == nil || msg.Selection != nil || requests != 1 || cmd != nil {
				t.Fatalf("failed switch proceeded to cap or invented confirmation: %+v requests=%d", msg, requests)
			}
			if app.ActiveSession.Model != "old" || app.Chat.Model != "old" || app.ActiveSession.Effort != "low" || app.Chat.Effort != "low" || app.State != AppStateModelPicker || app.ModelPicker.Saving || app.ModelPicker.Error == "" {
				t.Fatal("failed switch changed confirmed state or failed to settle picker")
			}
		})
	}
}

func TestModelChangeIgnoresStaleSessionOrGeneration(t *testing.T) {
	for _, scenario := range []struct {
		name, sessionID string
		generation      int
	}{
		{"session", "other", 1},
		{"generation", "session", 0},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			app := NewAppModel(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Settings: daemon.Settings{Profiles: config.Profiles{}}}, &daemon.Session{ID: "session", Model: "old"}, "", false, nil)
			t.Cleanup(app.Chat.Close)
			app.State, app.ModelPicker.Saving, app.ModelGen = AppStateModelPicker, true, 1
			updated, cmd := app.Update(modelChangedMsg{
				Selection: &daemon.ModelSelection{Model: "stale"},
				Err:       errors.New("stale failure"), SessionID: scenario.sessionID, Gen: scenario.generation,
			})
			app = updated.(*AppModel)
			if cmd != nil || app.ActiveSession.Model != "old" || app.Chat.Model != "old" || app.State != AppStateModelPicker || !app.ModelPicker.Saving || app.ModelPicker.Error != "" || len(app.Chat.Notices) != 0 {
				t.Fatal("stale result changed current session, picker, or notices")
			}
		})
	}
}

func TestModelChangePreservesScreenAfterLeavingPicker(t *testing.T) {
	app := NewAppModel(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Settings: daemon.Settings{Profiles: config.Profiles{}}}, &daemon.Session{ID: "session", Model: "old"}, "", false, nil)
	t.Cleanup(app.Chat.Close)
	app.State, app.ModelGen = AppStateSessionPicker, 1
	updated, cmd := app.Update(modelChangedMsg{
		Selection: &daemon.ModelSelection{Model: "confirmed"}, SessionID: "session", Gen: 1,
	})
	app = updated.(*AppModel)
	if cmd != nil || app.ActiveSession.Model != "confirmed" || app.Chat.Model != "confirmed" || app.State != AppStateSessionPicker {
		t.Fatal("confirmed switch failed to update its session or changed an unrelated screen")
	}
}

func TestCapsSaveAsOneConditionalWrite(t *testing.T) {
	for _, scenario := range []struct {
		name string
		caps daemon.ModelCapsRequest
		want map[string]any
	}{
		{"raise", daemon.ModelCapsRequest{CapKey: "provider/cap", Raise: new(true)}, map[string]any{"raised_caps": map[string]any{"provider/cap": true}}},
		{"window", daemon.ModelCapsRequest{CapKey: "provider/cap", CompactAt: new(100_000)}, map[string]any{"compact_at": map[string]any{"provider/cap": float64(100_000)}}},
		{"cleared", daemon.ModelCapsRequest{CapKey: "provider/cap", CompactAt: new(0)}, map[string]any{"compact_at": map[string]any{"provider/cap": nil}}},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			var writes []map[string]any
			var observed string
			conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
				var body map[string]any
				_ = json.NewDecoder(r.Body).Decode(&body)
				writes, observed = append(writes, body), r.Header.Get("If-Match")
				_ = json.NewEncoder(w).Encode(testwire.SettingsChange("models", testwire.Settings()["models"]))
			})
			app := NewAppModel(conn, Bootstrap{}, &daemon.Session{ID: "session"}, "", false, nil)
			t.Cleanup(app.Chat.Close)
			app.SettingsETags = map[string]string{"models": "\"models-a\""}
			msg := app.saveCapsCmd(ModelPickerCapsMsg{Generation: 1, Caps: scenario.caps})().(modelCapsSavedMsg)
			if msg.Err != nil || msg.Generation != 1 || msg.ETag == "" {
				t.Fatalf("save failed: %+v", msg)
			}
			if len(writes) != 1 || !reflect.DeepEqual(writes[0], scenario.want) || observed != "\"models-a\"" {
				t.Fatalf("model settings writes %v under %s, want one %v under models-a", writes, observed, scenario.want)
			}
			updated, _ := app.Update(msg)
			if app = updated.(*AppModel); app.SettingsETags["models"] != msg.ETag {
				t.Fatalf("models validator %q, want the saved %q", app.SettingsETags["models"], msg.ETag)
			}
		})
	}
}
