package tui

import (
	"albedo/cli/internal/daemon"
	"encoding/json"
	"errors"

	tea "charm.land/bubbletea/v2"
)

// pagesDoc is a page with rows in two badges, one with detail, and actions
// that cover a text, a secret, a choice and a confirmed chord.
func pagesDoc() *PageDocument {
	text := []daemon.FormField{{Name: "text", Label: "text", Type: "text", Required: true}}
	return &PageDocument{
		Title:   "work",
		Summary: "2 open · 2 resolved",
		Empty:   "no work items yet",
		Rows: []PageRow{
			{ID: "12", Text: "fix the webhook retry", Badge: "open", Tone: ToneWarning},
			{ID: "13", Text: "ship the picker", Badge: "open", Tone: ToneActive},
			{ID: "7", Text: "stale binary", Badge: "resolved", Tone: ToneMuted},
			{ID: "3", Text: "ruff not on PATH", Badge: "resolved", Tone: ToneMuted,
				Detail: "ruff is missing from PATH; the binary lives in pre-commit's env.\n\nsuggestion: document the canonical invocation"},
		},
		Actions: []PageAction{
			{ID: "add", Key: "ctrl+o", Label: "add", Fields: text},
			{ID: "edit", Key: "ctrl+e", Label: "edit", Row: true, Fields: text},
			{ID: "delete", Key: "ctrl+d", Label: "delete", Row: true, Confirm: true, Confirmation: "Delete this item?"},
			{ID: "toggle", Key: "ctrl+t", Label: "done", Row: true, Fields: []daemon.FormField{{Name: "done", Label: "done", Type: "boolean"}}},
			{ID: "secret", Key: "ctrl+g", Label: "new secret", Row: true, Fields: []daemon.FormField{{Name: "secret", Label: "replacement", Type: "secret", Required: true}}},
		},
	}
}

func pagesModel(width, height int, doc *PageDocument) PageViewModel {
	m := NewPageViewModel(nil, "s", "/work")
	m.SetSize(width, height)
	m.setDoc(doc)
	m.Busy = false
	return m
}

// pagesChord is a ctrl chord press, the way actions are reached.
func pagesChord(letter rune) tea.KeyPressMsg {
	return tea.KeyPressMsg{Code: letter, Mod: tea.ModCtrl}
}

func pagesShot(keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := pagesModel(width, height, pagesDoc())
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// pagesDocShot draws a page whose document change made, after keys.
func pagesDocShot(change func(*PageDocument), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		doc := pagesDoc()
		change(doc)
		m := pagesModel(width, height, doc)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// pagesStatusField is a choice of four, more than fit on one narrow line.
func pagesStatusField() daemon.FormField {
	var field daemon.FormField
	raw := `{"name": "status", "label": "status", "type": "choice", "required": true, "choices": [
		{"label": "open", "value": "open"}, {"label": "in progress", "value": "active"},
		{"label": "blocked", "value": "blocked"}, {"label": "done", "value": "done"}, {"label": "cancelled", "value": "cancelled"}]}`
	if err := json.Unmarshal([]byte(raw), &field); err != nil {
		panic(err)
	}
	return field
}

func init() {
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	registerShots("pages",
		shotState{"list", pagesShot()},
		shotState{"jobs-nested", func(width, height int) string {
			doc := &PageDocument{
				Title:   "jobs",
				Summary: "2 background jobs running",
				Empty:   "no background jobs running",
				Rows: []PageRow{
					{
						ID:   "s/call-1",
						Text: "watch CI pipelines for 22b97eb1 and 03d1d869 · 26 min",
						Tone: ToneActive,
						Detail: "running 26 min · cell\n↳ cargo test --release --locked · running 3 min\n\n" +
							"(・ω・)ﾉ waiting for output…\n\n" +
							"```python\n# watch CI pipelines for 22b97eb1 and 03d1d869\nimport asyncio\nchild = run(\"cargo\", \"test\", \"--release\", \"--locked\")\nfor attempt in range(30):\n    await asyncio.sleep(20)\n```",
					},
					{
						ID:     "job-2",
						Text:   "  └ cargo test --release --locked · pid 4201 · 3 min",
						Tone:   ToneActive,
						Detail: "running 3 min · command · pid 4201",
					},
					{
						ID:     "job-3",
						Text:   "nix develop -c npm --prefix web run check · pid 4188 · 4 min",
						Tone:   ToneActive,
						Detail: "running 4 min · command · pid 4188",
					},
				},
				Actions: []PageAction{
					{ID: "stop", Key: "ctrl+x", Label: "stop", Row: true, Confirm: true, Confirmation: "stop this background job?"},
				},
			}
			m := NewPageViewModel(nil, "s", "/jobs")
			m.SetSize(width, height)
			m.setDoc(doc)
			m.Busy = false
			return m.View()
		}},
		shotState{"filtering", pagesShot(shotTyped("ruff")...)},
		shotState{"no-match", pagesShot(shotTyped("zzz")...)},
		shotState{"row-detail", pagesShot(down, down, down)},
		shotState{"confirm", pagesShot(pagesChord('d'))},
		shotState{"text-prompt", pagesShot(pagesChord('o'))},
		shotState{"secret-prompt", pagesShot(down, down, down, pagesChord('g'), tea.KeyPressMsg{Code: 's', Text: "s"})},
		shotState{"choice-prompt", pagesShot(down, pagesChord('t'))},
		shotState{"actions-menu", pagesShot(pagesChord('a'))},
		shotState{"busy", func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Busy = true
			return m.View()
		}},
		shotState{"notice", func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Notice = "added: write the release notes"
			return m.View()
		}},
		shotState{"error", func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Error = "daemon refused the change"
			return m.View()
		}},
		shotState{"no-detail", pagesDocShot(func(doc *PageDocument) { doc.Rows[3].Detail = "" })},
		shotState{"second-field", pagesDocShot(func(doc *PageDocument) {
			doc.Actions[0].Fields = append(doc.Actions[0].Fields, daemon.FormField{Name: "notes", Label: "notes", Type: "text", Description: "what done looks like"})
		}, append(append([]tea.Msg{pagesChord('o')}, shotTyped("write the release notes")...), enter)...)},
		shotState{"choice-many", pagesDocShot(func(doc *PageDocument) {
			doc.Actions[3].Fields = []daemon.FormField{pagesStatusField()}
		}, down, pagesChord('t'))},
		shotState{"long-row", pagesDocShot(func(doc *PageDocument) {
			doc.Rows[0].Text = "fix the webhook retry so a 502 from the receiver backs off instead of hammering it every second until the queue drains"
		})},
		shotState{"prompt-error", pagesShot(pagesChord('o'), enter)},
		shotState{"empty", func(width, height int) string {
			doc := pagesDoc()
			doc.Rows = nil
			return pagesModel(width, height, doc).View()
		}},
		shotState{"loading", func(width, height int) string {
			m := NewPageViewModel(nil, "s", "/work")
			m.SetSize(width, height)
			return m.View()
		}},
		shotState{"load-failed", func(width, height int) string {
			m := NewPageViewModel(nil, "s", "/work")
			m.SetSize(width, height)
			m, _ = m.Update(pageLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}
