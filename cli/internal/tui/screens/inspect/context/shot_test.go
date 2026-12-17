package contextscreen

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"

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
func contextModel(width, height int) Model {
	m := New(nil, "s")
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
func contextReader(width, height int, page daemon.ContextPage) Model {
	m := contextModel(width, height)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Data: &page})
	return m
}

func historyPage() daemon.ContextPage {
	content := "user: add a retry to the webhook sender\n" +
		strings.Repeat("assistant: looked at internal/hooks/sender.go and the queue it drains into\n", 40)
	return daemon.ContextPage{Content: content, Pages: 9}
}

// sizedContext is the inspector with the request's size, as its strategy
// measured it, shown above the sections.
func sizedContext(size daemon.Size, provider *int) func(width, height int) string {
	return func(width, height int) string {
		snapshot := contextSnapshot()
		trigger := 150000
		snapshot.Compaction = daemon.CompactionState{Strategy: "rolling", Status: "not_needed", TriggerTokens: &trigger, Size: &size, ProviderInputTokens: provider}
		m := New(nil, "s")
		m.SetSize(width, height)
		m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: snapshot})
		return m.View()
	}
}

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	tuishots.Register("context",
		tuishots.State{Name: "list", View: contextShot(down, down)},
		tuishots.State{Name: "no-content", View: contextShot(down, down, down)},
		tuishots.State{Name: "filtering", View: contextShot(tuishots.Typed("hist")...)},
		tuishots.State{Name: "no-match", View: contextShot(tuishots.Typed("zzz")...)},
		tuishots.State{Name: "reader", View: func(width, height int) string {
			m := contextReader(width, height, historyPage())
			return m.View()
		}},
		tuishots.State{Name: "reader-scrolled", View: func(width, height int) string {
			m := contextReader(width, height, historyPage())
			m.View()
			for range 12 {
				m, _ = m.Update(down)
			}
			return m.View()
		}},
		tuishots.State{Name: "reader-loading", View: func(width, height int) string {
			m := contextModel(width, height)
			m, _ = m.Update(down)
			m, _ = m.Update(down)
			m, _ = m.Update(enter)
			return m.View()
		}},
		tuishots.State{Name: "reader-failed", View: func(width, height int) string {
			m := contextModel(width, height)
			m, _ = m.Update(down)
			m, _ = m.Update(down)
			m, _ = m.Update(enter)
			m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Err: errors.New("page 1 is no longer available")})
			return m.View()
		}},
		tuishots.State{Name: "reader-omitted", View: func(width, height int) string {
			page := historyPage()
			page.Omitted = "earlier turns were dropped from this request"
			m := contextReader(width, height, page)
			return m.View()
		}},
		tuishots.State{Name: "long-list", View: func(width, height int) string {
			snapshot := contextSnapshot()
			history := snapshot.Sections[2]
			snapshot.Sections = snapshot.Sections[:2]
			for turn := range 14 {
				section := history
				section.ID, section.Label = fmt.Sprintf("turn-%d", turn), fmt.Sprintf("Turn %d", turn+1)
				section.ItemCount, section.ByteCount, section.Pages = 4, 13000, 1
				snapshot.Sections = append(snapshot.Sections, section)
			}
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: snapshot})
			for range 12 {
				m, _ = m.Update(down)
			}
			return m.View()
		}},
		tuishots.State{Name: "reader-next-page", View: func(width, height int) string {
			m := contextReader(width, height, historyPage())
			m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyRight})
			page := historyPage()
			page.Page = 1
			m, _ = m.Update(contextPageLoadedMsg{Gen: m.Generation, SectionID: "history", Page: 1, Data: &page})
			return m.View()
		}},
		tuishots.State{Name: "size-counted", View: sizedContext(daemon.Size{Tokens: 48210, Measured: &daemon.MeasuredSize{Tokens: 48210, Counted: true}}, nil)},
		tuishots.State{Name: "size-counted-and-estimated", View: sizedContext(daemon.Size{
			Tokens:    48410,
			Measured:  &daemon.MeasuredSize{Tokens: 48210, Counted: true},
			Estimated: &daemon.EstimatedSize{Tokens: 200, Correction: &daemon.SizeCorrection{PerMille: 1310, Calibrated: true}},
		}, nil)},
		tuishots.State{Name: "size-reported-and-estimated", View: sizedContext(daemon.Size{
			Tokens:    51240,
			Measured:  &daemon.MeasuredSize{Tokens: 50000},
			Estimated: &daemon.EstimatedSize{Tokens: 1240, Correction: &daemon.SizeCorrection{PerMille: 1500, Reports: 1}},
		}, nil)},
		tuishots.State{Name: "size-estimated-only", View: sizedContext(daemon.Size{
			Tokens:    9800,
			Estimated: &daemon.EstimatedSize{Tokens: 9800, Correction: &daemon.SizeCorrection{PerMille: 1500}},
		}, nil)},
		tuishots.State{Name: "size-with-provider-input", View: sizedContext(daemon.Size{
			Tokens:    48410,
			Measured:  &daemon.MeasuredSize{Tokens: 48210, Counted: true},
			Estimated: &daemon.EstimatedSize{Tokens: 200, Correction: &daemon.SizeCorrection{PerMille: 1310, Calibrated: true}},
		}, new(48390))},
		tuishots.State{Name: "pending", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: &daemon.ContextSnapshot{State: "pending", Reason: "the session has not sent a request yet"}})
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Snapshot: &daemon.ContextSnapshot{State: "ready", Provider: "claude", Model: "claude-sonnet"}})
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil, "s")
			m.SetSize(width, height)
			m, _ = m.Update(contextSnapshotLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

// The gallery and fit check run here with this screen's private messages.
func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }

func TestContextContentStripsTerminalControls(t *testing.T) {
	raw := strings.Join(wrapContextContent("\x1b]0;evil\x07alpha\x1b[45m\x07\nbeta", 40), "\n")
	if raw != "alpha \nbeta" {
		t.Fatalf("wrapped content = %q", raw)
	}
}
