// A live draw renders the reply's open block and keeps the blocks that already
// finished, so the rows it shows have to be exactly what rendering the whole
// reply at once gives: the daemon e2e never sees a live view, and a reply that
// reflowed when it settled would only show up here.
package transcript

import (
	"slices"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
)

var liveSampleReply = strings.Join([]string{
	"### where the rows come from",
	"",
	"the transcript holds each entry's rows, and a reply still arriving holds only",
	"the block it is writing: `markdownPiece` renders that block against the one",
	"before it.",
	"",
	"- the finished blocks are framed once",
	"- the open block is rendered again on each draw",
	"- every row is wrapped to the body width and hung on the rail",
	"",
	"| piece | cost |",
	"| --- | --- |",
	"| finished block | once |",
	"| open block | per draw |",
	"",
	"```go",
	"func (g *growingMarkdown) grow(text string, width int) bool {",
	"",
	"\treturn g.scanned <= len(text)",
	"}",
	"```",
	"",
	"$$",
	`\sum_{i=0}^{n} i = \frac{n(n+1)}{2}`,
	"$$",
	"",
	"and a closing paragraph, with `inline code` in it.",
	"",
}, "\n")

// liveDeltas cuts text into the uneven pieces a provider streams.
func liveDeltas(text string, size int) []string {
	var deltas []string
	for at := 0; at < len(text); {
		end := min(len(text), at+size+at%(size*3))
		for end < len(text) && text[end]&0xc0 == 0x80 {
			end++
		}
		deltas = append(deltas, text[at:end])
		at = end
	}
	return deltas
}

func TestLiveRowsMatchAWholeRender(t *testing.T) {
	for _, kind := range []struct {
		name  string
		event daemon.EventType
		entry EntryKind
		flags DisplayFlags
	}{
		{name: "reply", event: daemon.EventText, entry: EntryAssistant},
		{name: "thought", event: daemon.EventThinking, entry: EntryThinking, flags: DisplayFlags{Thinking: true}},
	} {
		for _, text := range []struct{ name, body string }{
			// a line reaching across blank lines keeps the reply whole, which
			// falls back to rendering it every draw
			{name: "raw html", body: "intro\n\n<pre>\nkeep\n\nthis\n</pre>\n\nafter"},
			{name: "sections", body: liveSampleReply},
		} {
			for _, width := range []int{36, 96} {
				t.Run(kind.name+"/"+text.name, func(t *testing.T) {
					var state State
					history := state.Apply(daemon.StreamEvent{Type: daemon.EventUser, Text: "write it out", Source: "chat"}, "albedo")
					renderer := Renderer{bodyWidth: width}
					body := text.body
					if kind.entry == EntryThinking {
						body = "considering\n\n" + body
					}
					for i, delta := range liveDeltas(body, 7) {
						state.Apply(daemon.StreamEvent{Type: kind.event, Text: delta, MessageID: "live-1"}, "albedo")
						entry, _ := state.ActiveEntry("albedo")
						want, _ := renderer.Block(history, entry, kind.flags)
						var rows []string
						renderer, rows = renderer.RenderLive(history, entry, kind.flags, i > 0)
						if !slices.Equal(rows, want) {
							t.Fatalf("delta %d (%q): live rows differ from a whole render\n got %q\nwant %q", i, delta, rows, want)
						}
					}
					live := renderer.live
					if live == nil || len(live.rows) == 0 {
						t.Fatalf("nothing was kept between draws: %+v", live)
					}
					// the blocks that finished were framed once, not again per draw
					if text.name == "sections" && live.blocks.blockStart == 0 {
						t.Fatal("no block finished, so every draw rendered the whole reply")
					}
				})
			}
		}
	}
}

// A summarized note folds to one row and opens to its full text.
func TestJobNoteFoldsAndOpens(t *testing.T) {
	entry := Entry{Kind: EntryNote, Text: "job finished (exit_code=1, ran 4.2s): /usr/bin/cargo test --workspace --no-fail-fast", Timestamp: 7}
	renderer := Renderer{}
	folded := ansi.Strip(renderer.RenderEntry(entry, DisplayFlags{}, 100))
	if strings.Contains(folded, "\n") || !strings.Contains(folded, "cargo test --workspace --no-fail-fast · exit 1 · 4.2s") || strings.Contains(folded, "/usr/bin") {
		t.Fatalf("folded note: %q", folded)
	}
	if act, ok := ActionOf(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !ok || act != (RowAction{VerbMore, EntryKey(entry)}) {
		t.Fatalf("folded note has no fold action: %v %v", act, ok)
	}
	renderer = renderer.Toggle(EntryKey(entry))
	if opened := ansi.Strip(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !strings.Contains(opened, "exit_code=1") || !strings.Contains(opened, "/usr/bin/cargo") {
		t.Fatalf("opened note: %q", opened)
	}
}
