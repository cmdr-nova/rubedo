package chrome

import (
	"slices"
	"strings"
	"sync"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// FooterLine is the keys on the left and a status on the right. When both
// do not fit, an urgent status (an error, a notice, work in flight) takes
// a row of its own above the keys, and any other status gives way to them.
// Narrow footers drop secondary actions before the exit hint.
func FooterLine(width int, hints []Hint, status string, urgent bool) string {
	line, _ := LayoutFooter(width, hints, status, urgent)
	return line
}

type FooterSpan struct {
	Key        string
	Start, End int
}

// footerLayout is the last footer laid out and what it was laid out from: a
// screen asks for the same footer with every frame, and laying one out styles
// each hint several times over.
var footerLayout struct {
	sync.Mutex

	ink    Ink
	width  int
	hints  []Hint
	status string
	urgent bool
	line   string
	spans  []FooterSpan
}

// LayoutFooter measures the bindings chosen for the final row.
func LayoutFooter(width int, hints []Hint, status string, urgent bool) (string, []FooterSpan) {
	last := &footerLayout
	last.Lock()
	defer last.Unlock()
	if last.hints == nil || last.ink != CurrentInk || last.width != width || last.status != status ||
		last.urgent != urgent || !slices.Equal(last.hints, hints) {
		last.line, last.spans = layoutFooter(width, hints, status, urgent)
		last.ink, last.width, last.status, last.urgent = CurrentInk, width, status, urgent
		last.hints = append(make([]Hint, 0, len(hints)), hints...)
	}
	return last.line, slices.Clone(last.spans)
}

func layoutFooter(width int, hints []Hint, status string, urgent bool) (string, []FooterSpan) {
	if len(hints) == 0 {
		return StatusRows(width, status), nil
	}
	keys, visible := fitHints(hints, width-1)
	if status != "" {
		left, fits := fitHints(hints, width-ansi.StringWidth(status)-3)
		if left != "" && (urgent || left == keys) && ansi.StringWidth(left) <= width-ansi.StringWidth(status)-3 {
			return left + strings.Repeat(" ", width-ansi.StringWidth(left)-ansi.StringWidth(status)-1) + status, footerSpans(fits)
		}
	}
	spans := footerSpans(visible)
	if urgent && status != "" {
		return StatusRows(width, status) + "\n" + keys, spans
	}
	return keys, spans
}

// StatusRows is a status on rows of its own, wrapped to two at most.
func StatusRows(width int, status string) string {
	rows := strings.Split(lipgloss.Wrap(status, max(1, width-2), " /"), "\n")
	if len(rows) > 2 {
		rows = rows[:2]
		rows[1] = ansi.Truncate(rows[1], max(1, width-3), "") + "…"
	}
	return " " + strings.Join(rows, "\n ")
}

func footerSpans(hints []Hint) []FooterSpan {
	var spans []FooterSpan
	x := 1
	for _, h := range hints {
		end := x + ansi.StringWidth(KeyHints(h))
		if h.Key != "" {
			spans = append(spans, FooterSpan{h.Key, x, end})
		}
		x = end + 3
	}
	return spans
}
