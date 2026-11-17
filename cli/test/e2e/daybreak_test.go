//go:build unix

// CLI and TUI must transport explicit mode intent to the real daemon without
// confusing canonical model IDs or another account's entitlement. The fixture
// has dummy accounts and forbids every inference admission at the client edge.
package e2e

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"strings"
	"testing"

	"albedo/cli/internal/app"
	cliapp "albedo/cli/internal/cli"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui"
	tea "charm.land/bubbletea/v2"
)

func requireBlue(t *testing.T, session daemon.Session, access string) {
	t.Helper()
	if session.CyberAccess != access || session.Model != "fixture-codex" {
		t.Fatalf("saved model/mode = %q/%q, want fixture-codex/%q", session.Model, session.CyberAccess, access)
	}
}

func TestDaybreakCLIAndTUIParity(t *testing.T) {
	f := newBlueFixture(t)
	t.Run("creation-and-resume-json", func(t *testing.T) {
		for _, access := range []string{"standard", "daybreak_blue"} {
			stdout, stderr, err := f.run("new", t.TempDir(), "--cyber-access="+access)
			if err != nil {
				t.Fatalf("new: %v %s", err, stderr)
			}
			var result struct {
				Session  string
				Sessions []daemon.Session
			}
			if decodeErr := json.Unmarshal([]byte(stdout), &result); decodeErr != nil {
				t.Fatal(decodeErr)
			}
			expected := ""
			if access != "standard" {
				expected = access
			}
			requireBlue(t, f.session(t, result.Session), expected)
			resumed, stderr, err := f.run("resume", result.Session)
			if err != nil {
				t.Fatalf("resume: %v %s", err, stderr)
			}
			var reopened struct {
				Session  string
				Sessions []daemon.Session
			}
			if err := json.Unmarshal([]byte(resumed), &reopened); err != nil {
				t.Fatal(err)
			}
			for _, row := range reopened.Sessions {
				if row.ID == result.Session {
					requireBlue(t, row, expected)
				}
			}
		}
		stdout, stderr, err := f.run("new", t.TempDir())
		if err != nil {
			t.Fatalf("default new: %v %s", err, stderr)
		}
		var ordinary struct{ Session string }
		if decodeErr := json.Unmarshal([]byte(stdout), &ordinary); decodeErr != nil {
			t.Fatal(decodeErr)
		}
		requireBlue(t, f.session(t, ordinary.Session), "")
		models, stderr, err := f.run("models")
		if err != nil {
			t.Fatalf("models: %v %s", err, stderr)
		}
		if !strings.Contains(models, "blue/fixture-codex") || strings.Contains(models, "Daybreak") {
			t.Fatalf("noncanonical model list: %s", models)
		}
	})
	t.Run("picker-standard-blue-standard", func(t *testing.T) {
		session := f.create(t, "")
		d := driveTUIWithConnection(t, &session, f.connection)
		defer d.App.Chat.Close()
		d.Dispatch(tui.ChatOpenModelPickerMsg{})
		d.Type("daybreak")
		if view := d.View(); !strings.Contains(view, "fixture-codex · Daybreak Blue") {
			t.Fatalf("eligible row missing: %s", view)
		}
		choice, ok := d.Key(tea.KeyEnter).(tui.ModelPickerSelectMsg)
		if !ok || choice.CyberAccess != "daybreak_blue" || choice.Model != "fixture-codex" || choice.Provider != "blue" {
			t.Fatalf("wrong picker choice: %+v", choice)
		}
		d.Dispatch(choice)
		requireBlue(t, f.session(t, session.ID), "daybreak_blue")
		if !strings.Contains(d.View(), "Daybreak Blue") {
			t.Fatal("chat header lost Blue")
		}
		d.Dispatch(tui.ChatOpenModelPickerMsg{})
		if view := d.View(); !strings.Contains(view, "Daybreak Blue (current)") || !strings.Contains(view, "current") {
			t.Fatalf("current Blue absent: %s", view)
		}
		d.Dispatch(tui.ModelPickerCancelMsg{})
		d.Dispatch(tui.ChatExecuteCommandMsg{Name: "/effort", Args: "high"})
		requireBlue(t, f.session(t, session.ID), "daybreak_blue")
		d.Dispatch(tui.ChatOpenModelPickerMsg{})
		// A canonical-ID search offers Standard first, then its separate Blue row.
		d.Type("fixture-codex")
		choice, ok = d.Key(tea.KeyEnter).(tui.ModelPickerSelectMsg)
		if !ok || choice.CyberAccess != "" {
			t.Fatalf("canonical Standard choice: %+v", choice)
		}
		d.Dispatch(choice)
		requireBlue(t, f.session(t, session.ID), "")
		if strings.Contains(d.View(), "Daybreak Blue") {
			t.Fatal("Standard header retained Blue")
		}
	})
	t.Run("account-binding-refusal-and-stale-validator", func(t *testing.T) {
		session := f.create(t, "")
		for profile, want := range map[string]string{"blue": "supported", "ordinary": "unsupported", "unknown": "unknown"} {
			models, err := daemon.ListSessionProfileModels(t.Context(), f.connection, session.ID, profile)
			if err != nil {
				t.Fatal(err)
			}
			found := false
			for _, model := range models {
				if model.ID == "fixture-codex" {
					found = true
					if model.CyberStatus != want {
						t.Fatalf("%s catalog=%s want %s detail=%s", profile, model.CyberStatus, want, model.CyberDetail)
					}
				}
			}
			if !found {
				t.Fatalf("%s catalog omitted canonical model", profile)
			}
			if want != "supported" {
				_, err = daemon.SelectModel(t.Context(), f.connection, session.ID, daemon.ModelSelectionRequest{Provider: profile, Model: "fixture-codex", CyberAccess: new("daybreak_blue"), ETag: session.ETag})
				if err == nil {
					t.Fatalf("%s permitted Blue", profile)
				}
				requireBlue(t, f.session(t, session.ID), "")
			}
		}
		// A refusal is not a successful TUI switch, nor a saved-mode display.
		d := driveTUIWithConnection(t, &session, f.connection)
		defer d.App.Chat.Close()
		d.Dispatch(tui.ChatOpenModelPickerMsg{})
		d.Dispatch(tui.ModelPickerSelectMsg{Provider: "ordinary", Model: "fixture-codex", CyberAccess: "daybreak_blue"})
		if d.App.ActiveSession.CyberAccess != "" || d.App.ModelPicker.Error == "" {
			t.Fatalf("refused UI switch fabricated success: %s", d.View())
		}
		_, err := daemon.SelectModel(t.Context(), f.connection, session.ID, daemon.ModelSelectionRequest{Provider: "blue", Model: "fixture-codex", CyberAccess: new("daybreak_blue"), ETag: `"stale"`})
		if api, ok := errors.AsType[*daemon.APIError](err); !ok || api.StatusCode != 412 {
			t.Fatalf("stale validator accepted: %v", err)
		}
		requireBlue(t, f.session(t, session.ID), "")
	})
	t.Run("explicit-prompt-flags-atomic-and-no-change-retention", func(t *testing.T) {
		session := f.create(t, "daybreak_blue")
		// Only input admission is blocked: all configuration reads/writes reach the
		// real daemon. No dummy-account inference can leave this fixture.
		guard := &blueInputGuard{next: f.connection.HTTPClient().Transport}
		if guard.next == nil {
			guard.next = http.DefaultTransport
		}
		f.connection.HTTPClient().Transport = guard
		defer func() { f.connection.HTTPClient().Transport = guard.next }()
		service := &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return f.connection, nil }}
		for _, step := range []struct {
			access  string
			args    []string
			patches int
		}{
			{"daybreak_blue", nil, 0},
			{"", []string{"--cyber-access=standard"}, 1},
			{"daybreak_blue", []string{"--cyber-access=daybreak_blue"}, 1},
			{"", []string{"--model=blue/fixture-codex", "--cyber-access=standard"}, 1},
			{"daybreak_blue", []string{"--model=blue/fixture-codex", "--cyber-access=daybreak_blue"}, 1},
		} {
			guard.patches = nil
			args := append([]string{"--prompt=never sent", "--session=" + session.ID}, step.args...)
			err := cliapp.Execute(t.Context(), args, cliapp.Dependencies{Application: service, Workspace: session.Workspace}, cliapp.Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard})
			if err == nil || !strings.Contains(err.Error(), "fixture blocks inference") {
				t.Fatalf("prompt did not stop at admission: %v", err)
			}
			requireBlue(t, f.session(t, session.ID), step.access)
			if len(guard.patches) != step.patches {
				t.Fatalf("%v made %d selection writes", step.args, len(guard.patches))
			}
			for _, patch := range guard.patches {
				if _, explicit := patch["cyber_access"]; !explicit {
					t.Fatal("mode omitted from atomic selection")
				}
				if len(step.args) == 2 && patch["model"] != "fixture-codex" {
					t.Fatal("model/access split across patches")
				}
			}
		}

		for _, profile := range []string{"ordinary", "unknown"} {
			guard.inputs = 0
			err := cliapp.Execute(t.Context(), []string{"--prompt=never sent", "--session=" + session.ID, "--model=" + profile + "/fixture-codex", "--cyber-access=daybreak_blue"}, cliapp.Dependencies{Application: service, Workspace: session.Workspace}, cliapp.Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard})
			if err == nil || strings.Contains(err.Error(), "fixture blocks inference") || guard.inputs != 0 {
				t.Fatalf("%s Blue rejection fell through to input: %v admissions=%d", profile, err, guard.inputs)
			}
			requireBlue(t, f.session(t, session.ID), "daybreak_blue")
		}
		workspace := t.TempDir()
		err := cliapp.Execute(t.Context(), []string{"--prompt=never sent", "--cyber-access=daybreak_blue"}, cliapp.Dependencies{Application: service, Workspace: workspace}, cliapp.Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard})
		if err == nil || !strings.Contains(err.Error(), "fixture blocks inference") {
			t.Fatalf("new prompt: %v", err)
		}
		sessions, err := daemon.ListSessions(t.Context(), f.connection)
		if err != nil {
			t.Fatal(err)
		}
		count := 0
		for _, created := range sessions {
			if created.Workspace == workspace {
				count++
				requireBlue(t, created, "daybreak_blue")
			}
		}
		if count != 1 {
			t.Fatalf("new Blue prompt created %d sessions", count)
		}
	})
	t.Run("saved-blue-unknown-is-not-current-entitlement", func(t *testing.T) {
		session := f.create(t, "daybreak_blue")
		// The pinned account disappears after the session was saved.
		f.removeBlueAccount(t)
		resumed := f.session(t, session.ID)
		requireBlue(t, resumed, "daybreak_blue")
		d := driveTUIWithConnection(t, &resumed, f.connection)
		defer d.App.Chat.Close()
		if !strings.Contains(d.View(), "Daybreak Blue") {
			t.Fatal("resumed header dropped saved intent")
		}
		d.Dispatch(tui.ChatOpenModelPickerMsg{})
		if !strings.Contains(d.View(), "Daybreak Blue (current)") {
			t.Fatalf("saved Blue current marker absent: %s", d.View())
		}
		d.Type("daybreak blue")
		if choice := d.Key(tea.KeyEnter); choice != nil {
			t.Fatalf("unknown catalog offered Blue action: %s", d.View())
		}
		// A profile/model change without explicit access clears saved Blue.
		d.Dispatch(tui.ModelPickerCancelMsg{})
		d.Dispatch(tui.ChatExecuteCommandMsg{Name: "/model", Args: "ordinary/fixture-codex"})
		requireBlue(t, f.session(t, session.ID), "")
	})
}

func TestDaybreakUnconfiguredCreationFailsBeforeLogin(t *testing.T) {
	f := newBlueFixture(t)
	profiles, err := daemon.ProviderProfiles(t.Context(), f.connection)
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"unknown", "unpinned", "ordinary", "blue"} {
		if deleteErr := daemon.DeleteProvider(t.Context(), f.connection, name, profiles); deleteErr != nil {
			t.Fatal(deleteErr)
		}
		profiles, err = daemon.ProviderProfiles(t.Context(), f.connection)
		if err != nil {
			t.Fatal(err)
		}
	}
	workspace := t.TempDir()
	service := app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return f.connection, nil }}
	opened, err := service.PrepareOpen(t.Context(), app.OpenOptions{Workspace: workspace, Fresh: true, Terminal: true, CyberAccess: new("daybreak_blue")})
	if err == nil || opened.Selected != nil || opened.LoginRequired {
		t.Fatalf("explicit Blue silently entered login: error=%v login=%v", err, opened.LoginRequired)
	}
	ordinary, err := service.PrepareOpen(t.Context(), app.OpenOptions{Workspace: workspace, Fresh: true, Terminal: true, CyberAccess: new("")})
	if err != nil || !ordinary.LoginRequired || ordinary.Selected != nil {
		t.Fatalf("Standard changed ordinary login: %+v %v", ordinary, err)
	}
	sessions, err := daemon.ListSessions(t.Context(), f.connection)
	if err != nil {
		t.Fatal(err)
	}
	for _, session := range sessions {
		if session.Workspace == workspace {
			t.Fatal("unconfigured Blue allocated a session")
		}
	}
}

type blueInputGuard struct {
	next    http.RoundTripper
	patches []map[string]any
	inputs  int
}

func (g *blueInputGuard) RoundTrip(request *http.Request) (*http.Response, error) {
	if request.Method == http.MethodPut && strings.Contains(request.URL.Path, "/inputs/") {
		g.inputs++
		return &http.Response{StatusCode: 400, Header: http.Header{"Content-Type": []string{"application/problem+json"}}, Body: io.NopCloser(strings.NewReader(`{"type":"about:blank","title":"Blocked","status":400,"code":"fixture_blocked","detail":"fixture blocks inference"}`)), Request: request}, nil
	}
	if request.Method == http.MethodPatch && strings.HasPrefix(request.URL.Path, "/sessions/") && strings.HasSuffix(request.URL.Path, "/configuration") {
		body, err := io.ReadAll(request.Body)
		if err != nil {
			return nil, err
		}
		request.Body = io.NopCloser(strings.NewReader(string(body)))
		var patch map[string]any
		if err := json.Unmarshal(body, &patch); err != nil {
			return nil, err
		}
		g.patches = append(g.patches, patch)
	}
	return g.next.RoundTrip(request)
}
