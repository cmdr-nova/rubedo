package tui

import (
	"fmt"
	"testing"

	"albedo/cli/internal/daemon"
)

func init() {
	registerShots("chat",
		shotState{name: "generating-titled", view: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p1",
				Name:   "python",
				Phase:  "generating",
				Title:  "find which go files label python cells",
				Code:   &daemon.ToolCodePreview{Text: "# find which go files label python cells\nprint(1)"},
			}, w, h)
		}},
		shotState{name: "generating-untitled", view: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p2",
				Name:   "python",
				Phase:  "generating",
				Code:   &daemon.ToolCodePreview{Text: "import os\nprint(os.getcwd())"},
			}, w, h)
		}},
		shotState{name: "running-titled", view: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p3",
				Name:   "python",
				Phase:  "running",
				Title:  "find which go files label python cells",
				Code:   &daemon.ToolCodePreview{Text: "print(1)"},
			}, w, h)
		}},
		shotState{name: "running-cjk", view: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p4",
				Name:   "python",
				Phase:  "running",
				Title:  "東京e\u0301界のファイルを検索する",
			}, w, h)
		}},
		shotState{name: "settled-titled", view: func(w, h int) string {
			return renderSettledChatShot("find which go files label python cells", "# find which go files label python cells\nprint(1)", w, h)
		}},
		shotState{name: "settled-no-title", view: func(w, h int) string {
			return renderSettledChatShot("", "import os\nprint(os.getcwd())", w, h)
		}},
		shotState{name: "settled-long-title", view: func(w, h int) string {
			return renderSettledChatShot("examine and categorize all repository files across multiple nested directory structures to compute statistics", "# examine and categorize all repository files across multiple nested directory structures to compute statistics\nx = 1", w, h)
		}},
		shotState{name: "settled-cjk-title", view: func(w, h int) string {
			return renderSettledChatShot("東京e\u0301界のファイルを検索する", "# 東京e\u0301界のファイルを検索する\nprint('done')", w, h)
		}},
		shotState{name: "fast-off", view: func(w, h int) string { return renderFastChatShot(false, w, h) }},
		shotState{name: "fast-on", view: func(w, h int) string { return renderFastChatShot(true, w, h) }},
		shotState{name: "direnv-blocked", view: renderDirenvChatShot},
	)
	for index, animation := range fastAnimations {
		for tick := range animation {
			shotScreens["chat"] = append(shotScreens["chat"], shotState{
				name: fmt.Sprintf("fast-faces-%d-frame-%d", index, tick),
				view: func(w, h int) string { return renderFastFaceShot(index, tick, w, h) },
			})
		}
	}
}

func renderLiveChatShot(progress *daemon.ToolProgress, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:     daemon.EventToolProgress,
		Progress: progress,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderSettledChatShot(title, code string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:       daemon.EventTool,
		ToolName:   "python",
		ToolTitle:  title,
		ToolArgs:   map[string]any{"code": code},
		ToolResult: `{"status":"ok","output":"done"}`,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderFastFaceShot(index, tick, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Fast: true}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Running = true
	phase := daemon.PhasePreparing
	m.Status.Phase = &phase
	m.SetSize(width, height)
	m.ProgressFrame = tick
	for m.moodSeed = 0; m.phaseMood().pick(m.moodSeed, len(fastAnimations)) != index; m.moodSeed++ {
	}
	return m.View()
}

func renderFastChatShot(fast bool, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Effort: "high", Fast: fast}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	return m.View()
}

// renderDirenvChatShot is a fresh chat whose folder's .envrc direnv blocks.
func renderDirenvChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	m, _ = m.Update(ChatDirenvMsg{SessionID: session.ID, Generation: m.Generation, Workspace: session.Workspace, Envrc: session.Workspace + "/.envrc"})
	m.refreshViewportContent()
	return m.View()
}

func TestShotGalleryChat(t *testing.T) {
	shotTerminal(t)
	for _, state := range shotScreens["chat"] {
		for _, size := range shotSizes {
			view := state.view(size.width, size.height)
			if view == "" {
				t.Errorf("chat/%s drew nothing at %s", state.name, size.name)
			}
			shot(t, "chat--"+state.name+"--"+size.name, view)
		}
	}
}
