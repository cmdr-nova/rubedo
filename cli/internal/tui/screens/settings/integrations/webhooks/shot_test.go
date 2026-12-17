// Gallery states of the Webhooks screen; TestShotGallery/webhooks draws them.
// Without ALBEDO_SHOT_DIR they are only built, which keeps each one buildable.
package webhooks

import (
	"errors"
	"fmt"
	"slices"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// galleryHooks are the fixtures every webhooks state starts from: one queued
// hook, one quiet hook under the same session, and one off hook under another.
var galleryHooks = []webhookEntry{
	{ID: "wh1", Session: "s", Name: "deploy", Enabled: true, URL: "https://albedo.example/extensions/webhooks/hooks/wh1/deliveries", Header: "x-hub-signature-256", Prefix: "sha256=", Queued: 2, Deferred: "session busy"},
	{ID: "wh3", Session: "s", Name: "alerts", Enabled: true, URL: "/extensions/webhooks/hooks/wh3/deliveries", Header: "x-albedo-signature", Prefix: "sha256="},
	{ID: "wh2", Session: "t", Name: "grafana", URL: "/extensions/webhooks/hooks/wh2/deliveries", Header: "x-albedo-signature", Prefix: "sha256="},
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	shiftTab := tea.KeyPressMsg{Code: tea.KeyTab, Mod: tea.ModShift}
	ctrl := func(r rune) tea.Msg { return tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl} }
	typed := func(text string) []tea.Msg {
		var keys []tea.Msg
		for _, r := range text {
			keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
		}
		return keys
	}
	reveal := func(m *Model) {
		//nolint:gosec // G101: synthetic webhook secret fixture for screenshot gallery.
		m.Reveal = &webhookSecret{Hook: "deploy", Session: "s", Secret: "whsec_9fQ2xLr7Tq1mZ0vBcW4yHs8dNe3KpA6u"}
	}
	tuishots.Register("webhooks",
		tuishots.State{Name: "list", View: webhooksShot(nil)},
		tuishots.State{Name: "list-agent-on", View: webhooksShot(func(m *Model) { m.AgentManagement = true })},
		tuishots.State{Name: "cursor-off", View: webhooksShot(nil, down, down)},
		tuishots.State{Name: "filtering", View: webhooksShot(nil, typed("grafana")...)},
		tuishots.State{Name: "filter-session", View: webhooksShot(nil, typed("release")...)},
		tuishots.State{Name: "no-match", View: webhooksShot(nil, typed("zzz")...)},
		tuishots.State{Name: "confirm-delete", View: webhooksShot(nil, ctrl('d'))},
		tuishots.State{Name: "confirm-new-secret", View: webhooksShot(nil, ctrl('g'))},
		tuishots.State{Name: "saving", View: webhooksShot(nil, enter)},
		tuishots.State{Name: "save-failed", View: func(w, h int) string {
			m := webhooksModel(w, h, nil)
			m, _ = m.Update(enter)
			m, _ = m.Update(webhooksSavedMsg{Gen: m.Generation, Err: errors.New("daemon refused the change: webhook etag is stale")})
			return m.View()
		}},
		tuishots.State{Name: "long-name", View: webhooksListShot(append([]webhookEntry{longHook}, galleryHooks...))},
		tuishots.State{Name: "many-hooks", View: webhooksListShot(manyHooks(), slices.Repeat([]tea.Msg{down}, 14)...)},
		tuishots.State{Name: "notice", View: webhooksShot(func(m *Model) {
			m.Notice = "deploy disabled. New deliveries will receive a 404 response."
		})},
		tuishots.State{Name: "copied-url", View: webhooksShot(nil, ctrl('l'))},
		tuishots.State{Name: "not-listening", View: webhooksShot(func(m *Model) { m.Mounted = false })},
		tuishots.State{Name: "loading", View: func(w, h int) string {
			m := New(nil, "s")
			m.SetSize(w, h)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string {
			m := New(nil, "s")
			m.SetSize(w, h)
			m, _ = m.Update(webhooksLoadedMsg{Gen: m.Generation, Mounted: true, Sessions: webhookSessions})
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(w, h int) string {
			m := New(nil, "s")
			m.SetSize(w, h)
			m, _ = m.Update(webhooksLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
		tuishots.State{Name: "form-add", View: webhooksShot(nil, ctrl('o'))},
		tuishots.State{Name: "form-add-session", View: webhooksShot(nil, ctrl('o'), shiftTab)},
		tuishots.State{Name: "form-typed", View: webhooksShot(nil, append([]tea.Msg{ctrl('o')}, typed("ci-deploys")...)...)},
		tuishots.State{Name: "form-invalid", View: webhooksShot(nil, ctrl('o'), ctrl('s'))},
		tuishots.State{Name: "form-edit", View: webhooksShot(nil, ctrl('e'))},
		tuishots.State{Name: "form-save-failed", View: func(w, h int) string {
			m := webhooksModel(w, h, nil)
			for _, key := range slices.Concat([]tea.Msg{ctrl('o')}, typed("ci-deploys"), []tea.Msg{ctrl('s')}) {
				m, _ = m.Update(key)
			}
			m, _ = m.Update(webhooksSavedMsg{Gen: m.Generation, Err: errors.New("daemon refused the change: a webhook named ci-deploys already wakes this session")})
			return m.View()
		}},
		tuishots.State{Name: "reveal", View: webhooksShot(reveal)},
		tuishots.State{Name: "reveal-copied", View: webhooksShot(reveal, ctrl('l'))},
	)
}

// webhooksModel is the screen loaded with the gallery's hooks.
func webhooksModel(width, height int, setup func(*Model)) Model {
	m := New(nil, "s")
	m.SetSize(width, height)
	m, _ = m.Update(webhooksLoadedMsg{Gen: m.Generation, Mounted: true, Sessions: webhookSessions, Hooks: galleryHooks})
	if setup != nil {
		setup(&m)
	}
	return m
}

// webhooksListShot is the screen loaded with hooks instead of the gallery's.
func webhooksListShot(hooks []webhookEntry, keys ...tea.Msg) func(width, height int) string {
	return webhooksShot(func(m *Model) { m.setHooks(hooks) }, keys...)
}

// longHook has the longest name a hook may have, and deliveries waiting.
var longHook = webhookEntry{ID: "wh9", Session: "s", Name: "github-actions-release-pipeline-staging-eu-west-1-canary-deploys", Enabled: true, URL: "/extensions/webhooks/hooks/wh9/deliveries", Header: "x-hub-signature-256", Prefix: "sha256=", Queued: 14}

// manyHooks are more hooks than a screen holds, spread over both sessions.
func manyHooks() []webhookEntry {
	names := []string{"deploy", "alerts", "sentry", "stripe", "linear", "pagerduty", "renovate", "tangled-ci", "spindle", "uptime", "grafana", "status-page", "backups", "cert-expiry", "dns", "billing", "mailgun", "calendar", "rss", "nightly", "fuzz", "bench"}
	sessions := []string{"s", "t"}
	hooks := make([]webhookEntry, len(names))
	for i, name := range names {
		id := fmt.Sprintf("m%d", i)
		hooks[i] = webhookEntry{ID: id, Session: sessions[i*len(sessions)/len(names)], Name: name, Enabled: i%5 != 3, URL: "/extensions/webhooks/hooks/" + id + "/deliveries", Header: "x-albedo-signature", Prefix: "sha256="}
	}
	hooks[4].Queued = 3
	return hooks
}

func webhooksShot(setup func(*Model), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := webhooksModel(width, height, setup)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

func (m *Model) View() string { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }

var webhookSessions = []daemon.Session{
	{ID: "s", Title: "infra bot", Workspace: "/srv/infra"},
	{ID: "t", Title: "release notes", Workspace: "/srv/docs"},
}
