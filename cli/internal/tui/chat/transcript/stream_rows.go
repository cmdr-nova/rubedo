package transcript

import (
	"strings"

	"albedo/cli/internal/terminalclient/chrome"
)

// RenderLive owns the incremental renderer and resets it when the cached
// transcript or palette no longer describes the incoming entry.
func (r Renderer) RenderLive(before []Entry, entry Entry, flags DisplayFlags, sameEnd bool) (Renderer, []string) {
	if r.live == nil {
		r.live = &liveRender{}
	}
	live := r.live
	grows := entry.Kind == EntryAssistant || entry.Kind == EntryThinking
	switch {
	case !grows || !sameEnd || r.liveKind != entry.Kind ||
		live.ink != chrome.CurrentInk || !strings.HasPrefix(entry.Text, r.liveText):
		live.reset(r, before, entry, flags)
	case entry.Text != r.liveText:
		if !live.grow(r, entry, flags) {
			live.reset(r, before, entry, flags)
		}
	}
	r.liveKind, r.liveText = entry.Kind, entry.Text
	return r, live.shown
}

// liveRender is the entry streaming in as rows: the rows above its body, then
// the body's finished blocks, framed once, and the block still growing, framed
// again on each draw. shown is what the last draw left on screen.
//
// A finished piece ends at a position in the rendering rather than at a row's
// end: the padding that fills out a row arrives with the piece after it, so the
// line still growing is carried across Pieces, and framed with them.
type liveRender struct {
	// rows are the rows of the text so far, shown the same with the block
	// still growing framed on top; line is the row still arriving, and ink the
	// palette the rows were framed for.
	rows   []string
	shown  []string
	line   string
	ink    chrome.Ink
	blocks growingMarkdown
}

// reset renders the entry whole, which is what a new reply and one whose
// rendering changed under it need.
func (l *liveRender) reset(r Renderer, before []Entry, entry Entry, flags DisplayFlags) {
	l.ink, l.blocks = chrome.CurrentInk, growingMarkdown{}
	l.rows, l.line = r.LiveHead(before, entry, flags), ""
	l.shown = l.rows
	if !l.grow(r, entry, flags) {
		// text that cannot be split into blocks is rendered in one piece
		l.rows, _ = r.Block(before, entry, flags)
		l.shown, l.line = l.rows, ""
	}
}

// grow frames the lines the blocks that finished since the last draw completed,
// and frames the block still growing again on top of them. It reports false
// when the text has to be rendered whole.
func (l *liveRender) grow(r Renderer, entry Entry, flags DisplayFlags) bool {
	faint := entry.Kind == EntryThinking
	if faint && !flags.Thinking {
		// a thought hides its text until tools and thinking are shown
		return true
	}
	finished, open, ok := l.blocks.grow(entry.Text, r.TextWidth(), false)
	if !ok {
		return false
	}
	for _, piece := range finished {
		l.line += piece
		at := strings.LastIndexByte(l.line, '\n')
		if at < 0 {
			continue
		}
		l.rows = r.LiveBody(l.rows, entry, l.line[:at], faint)
		l.line = l.line[at+1:]
	}
	l.shown = r.LiveBody(l.rows, entry, l.line+open, faint)
	return true
}

// pendingRows are your messages the daemon has not echoed yet, greyed out at
// the end of the transcript where they will settle. Each follows whatever is
// live above it, so the rails and names join up as they will once settled.
