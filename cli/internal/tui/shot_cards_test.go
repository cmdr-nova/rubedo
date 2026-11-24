// Card selection must copy source, not ANSI escapes or wrapped panel padding.
// Daemon E2E cannot see the terminal's colored rows.
package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"
	"albedo/cli/internal/tui/chrome"
)

func init() {
	for _, light := range []bool{false, true} {
		theme := "dark"
		if light {
			theme = "light"
		}
		for _, sample := range []string{"python", "run", "wrapped", "file", "failed"} {
			tuishots.Register("cards", tuishots.State{Name: theme + "-" + sample, View: func(w, h int) string {
				before, styles := chrome.CurrentInk, chrome.DefaultStyles
				defer func() { chrome.CurrentInk, chrome.DefaultStyles = before, styles }()
				if light {
					palette := map[int]chrome.RGB{}
					for slot, hex := range map[int]string{chrome.AnsiRed: "#d20f39", chrome.AnsiGreen: "#40a02b", chrome.AnsiBlue: "#1e66f5", chrome.AnsiMagenta: "#8839ef", chrome.AnsiCyan: "#179299"} {
						palette[slot] = *chrome.ParseHex(hex)
					}
					colors, _ := chrome.MixInk(chrome.TermColors{Fg: chrome.ParseHex("#4c4f69"), Bg: chrome.ParseHex("#eff1f5"), Palette: palette})
					chrome.UseInk(colors)
				}
				conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
				session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5"}
				m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
				m.Flags.Tools = true
				m.Status.Idle = true
				m.SetSize(w, h)
				m.appendSettledEntry(cardShotEntry(sample))
				m.refreshViewportContent()
				return m.View()
			}})
		}
	}
}

func cardShotEntry(sample string) HistoryEntry {
	code := "# count source files\nfrom pathlib import Path\npaths = list(Path('src').rglob('*.gleam'))\nprint(len(paths))"
	trace := &daemon.ToolTrace{}
	output := "42 source files"
	switch sample {
	case "run":
		code = "# check the tui package\njob = run('go', '-C', 'cli', 'test', './internal/tui')\nprint(await job.text())"
		trace.Activities = []daemon.ToolActivity{{Kind: "run", Target: "go -C cli test ./internal/tui -run 'TestShotGallery/cards' -count=1"}}
		output = "ok  albedo/cli/internal/tui  0.046s"
	case "wrapped":
		code = "message = \"" + strings.Repeat("東京 é source files and tests; ", 6) + "\"\nprint(message)"
		output = "done"
	case "failed":
		code = "# read the missing file\nopen('missing.txt').read()"
		output = "FileNotFoundError: missing.txt"
	case "file":
		code = "# display the source file\ndisplay(source, title='main.go')"
		trace.Activities = []daemon.ToolActivity{{Kind: "display", Target: "main.go", Detail: "**main.go**\n\npackage main\n\nfunc main() {\n    println(\"hello\")\n}"}}
		output = ""
	}
	status := "completed"
	if sample == "failed" {
		status = "failed"
	}
	return HistoryEntry{Kind: EntryTool, ToolName: "python", ToolArgs: map[string]any{"code": code}, ToolResult: output, ToolStatus: status, ToolTrace: trace, Timestamp: 1}
}

func TestHighlightedCardCopiesPlainCode(t *testing.T) {
	tuishots.UseTerminal(t)
	entry := cardShotEntry("wrapped")
	renderer := TranscriptRenderer{highlights: &highlightCache{}}
	for _, width := range []int{70, 120} {
		rows := renderer.toolCard(entry, DisplayFlags{Tools: true}, width)
		// Select just the code; the output starts after the blank panel row.
		end := 1
		for end < len(rows) && rowText(rows[end]) != "" {
			end++
		}
		got := SelectedText(rows[1:end], Selection{Anchor: Point{Col: 1}, Head: Point{Row: end - 2, Col: width - 1}, Gutter: 1})
		if want := entry.ToolArgs["code"].(string); got != want {
			t.Fatalf("width %d: copied %q, want %q", width, got, want)
		}
	}
}
