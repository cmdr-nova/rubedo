// Card selection must copy source, not ANSI escapes or wrapped panel padding.
// Daemon E2E cannot see the terminal's colored rows.
package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
)

func init() {
	for _, light := range []bool{false, true} {
		theme := "dark"
		if light {
			theme = "light"
		}
		for _, sample := range []string{"python", "run", "wrapped", "file", "failed"} {
			registerShots("cards", shotState{name: theme + "-" + sample, view: func(w, h int) string {
				before, styles := transcriptInk, DefaultStyles
				defer func() { transcriptInk, DefaultStyles = before, styles }()
				if light {
					palette := map[int]rgb{}
					for slot, hex := range map[int]string{ansiRed: "#d20f39", ansiGreen: "#40a02b", ansiBlue: "#1e66f5", ansiMagenta: "#8839ef", ansiCyan: "#179299"} {
						palette[slot] = *parseHex(hex)
					}
					colors, _ := mixInk(termColors{fg: parseHex("#4c4f69"), bg: parseHex("#eff1f5"), palette: palette})
					useInk(colors)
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
	shotTerminal(t)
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
