package tui

import (
	"albedo/cli/internal/daemon"
	"errors"
	"fmt"

	tea "charm.land/bubbletea/v2"
)

func contextSnapshot() *daemon.ContextSnapshot {
	window := 200000
	return &daemon.ContextSnapshot{
		State: "ready", Provider: "claude", Model: "claude-sonnet", Protocol: "messages",
		ContextWindowTokens: &window,
		Compaction:          daemon.CompactionState{Strategy: "rolling", Status: daemon.CompactionNotNeeded},
		Sections: []daemon.ContextSection{
			{ID: "system", Label: "System instructions", Kind: "system", Source: "AGENTS.md + workspace", ItemCount: 3, ByteCount: 9120, Pages: 1, Preview: "You are albedo, a coding agent..."},
			{ID: "tools", Label: "Tool definitions", Kind: "tools", Source: "extensions", ItemCount: 14, ByteCount: 22040, Pages: 2},
			{ID: "history", Label: "Conversation history", Kind: "history", Source: "transcript", ItemCount: 58, ByteCount: 184320, Pages: 9, Preview: "user: add a retry to the webhook sender"},
			{ID: "input", Label: "Current input", Kind: "input", Source: "this turn", ItemCount: 1, ByteCount: 212},
		},
	}
}

// contextModel is the inspector with a ready snapshot, sized to the shot.
func contextModel(width, height int) ContextInspectorModel {
	m := NewContextInspectorModel(nil, "s")
	m.SetSize(width, height)
	m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: contextSnapshot()})
	return m
}

func contextShot(keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := contextModel(width, height)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// contextReader opens the history section with its first page loaded.
func contextReader(width, height int, page daemon.ContextPage) ContextInspectorModel {
	m := contextModel(width, height)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Data: &page})
	return m
}

func historyPage() daemon.ContextPage {
	content := "user: add a retry to the webhook sender\n"
	for range 40 {
		content += "assistant: looked at internal/hooks/sender.go and the queue it drains into\n"
	}
	return daemon.ContextPage{Content: content, Pages: 9}
}

// sizedContext is the inspector with the request's size, as its strategy
// measured it, shown above the sections.
func sizedContext(size daemon.Size, provider *int) func(width, height int) string {
	return func(width, height int) string {
		snapshot := contextSnapshot()
		trigger := 150000
		snapshot.Compaction = daemon.CompactionState{Strategy: "rolling", Status: "not_needed", TriggerTokens: &trigger, Size: &size, ProviderInputTokens: provider}
		m := NewContextInspectorModel(nil, "s")
		m.SetSize(width, height)
		m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: snapshot})
		return m.View()
	}
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	registerShots("context",
		shotState{"list", contextShot(down, down)},
		shotState{"no-content", contextShot(down, down, down)},
		shotState{"filtering", contextShot(shotTyped("hist")...)},
		shotState{"no-match", contextShot(shotTyped("zzz")...)},
		shotState{"reader", func(width, height int) string {
			return contextReader(width, height, historyPage()).View()
		}},
		shotState{"reader-scrolled", func(width, height int) string {
			m := contextReader(width, height, historyPage())
			m.View()
			for range 12 {
				m, _ = m.Update(down)
			}
			return m.View()
		}},
		shotState{"reader-loading", func(width, height int) string {
			m := contextModel(width, height)
			m, _ = m.Update(down)
			m, _ = m.Update(down)
			m, _ = m.Update(enter)
			return m.View()
		}},
		shotState{"reader-failed", func(width, height int) string {
			m := contextModel(width, height)
			m, _ = m.Update(down)
			m, _ = m.Update(down)
			m, _ = m.Update(enter)
			m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Err: errors.New("page 1 is no longer available")})
			return m.View()
		}},
		shotState{"reader-omitted", func(width, height int) string {
			page := historyPage()
			page.Omitted = "earlier turns were dropped from this request"
			return contextReader(width, height, page).View()
		}},
		shotState{"long-list", func(width, height int) string {
			snapshot := contextSnapshot()
			history := snapshot.Sections[2]
			snapshot.Sections = snapshot.Sections[:2]
			for turn := range 14 {
				section := history
				section.ID, section.Label = fmt.Sprintf("turn-%d", turn), fmt.Sprintf("Turn %d", turn+1)
				section.ItemCount, section.ByteCount, section.Pages = 4, 13000, 1
				snapshot.Sections = append(snapshot.Sections, section)
			}
			m := NewContextInspectorModel(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: snapshot})
			for range 12 {
				m, _ = m.Update(down)
			}
			return m.View()
		}},
		shotState{"reader-next-page", func(width, height int) string {
			m := contextReader(width, height, historyPage())
			m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyRight})
			page := historyPage()
			page.Page = 1
			m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Page: 1, Data: &page})
			return m.View()
		}},
		shotState{"size-counted", sizedContext(daemon.Size{Tokens: 48210, Measured: &daemon.MeasuredSize{Tokens: 48210, Counted: true}}, nil)},
		shotState{"size-counted-and-estimated", sizedContext(daemon.Size{
			Tokens:    48410,
			Measured:  &daemon.MeasuredSize{Tokens: 48210, Counted: true},
			Estimated: &daemon.EstimatedSize{Tokens: 200, Correction: &daemon.SizeCorrection{PerMille: 1310, Calibrated: true}},
		}, nil)},
		shotState{"size-reported-and-estimated", sizedContext(daemon.Size{
			Tokens:    51240,
			Measured:  &daemon.MeasuredSize{Tokens: 50000},
			Estimated: &daemon.EstimatedSize{Tokens: 1240, Correction: &daemon.SizeCorrection{PerMille: 1500, Reports: 1}},
		}, nil)},
		shotState{"size-estimated-only", sizedContext(daemon.Size{
			Tokens:    9800,
			Estimated: &daemon.EstimatedSize{Tokens: 9800, Correction: &daemon.SizeCorrection{PerMille: 1500}},
		}, nil)},
		shotState{"size-with-provider-input", sizedContext(daemon.Size{
			Tokens:    48410,
			Measured:  &daemon.MeasuredSize{Tokens: 48210, Counted: true},
			Estimated: &daemon.EstimatedSize{Tokens: 200, Correction: &daemon.SizeCorrection{PerMille: 1310, Calibrated: true}},
		}, new(48390))},
		shotState{"pending", func(width, height int) string {
			m := NewContextInspectorModel(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: &daemon.ContextSnapshot{State: "pending", Reason: "the session has not sent a request yet"}})
			return m.View()
		}},
		shotState{"empty", func(width, height int) string {
			m := NewContextInspectorModel(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: &daemon.ContextSnapshot{State: "ready", Provider: "claude", Model: "claude-sonnet"}})
			return m.View()
		}},
		shotState{"loading", func(width, height int) string {
			m := NewContextInspectorModel(nil, "s")
			m.SetSize(width, height)
			return m.View()
		}},
		shotState{"load-failed", func(width, height int) string {
			m := NewContextInspectorModel(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}
