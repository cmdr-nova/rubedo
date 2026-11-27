package terminalui

import (
	"slices"
	"strings"
)

// Conversation arranges a message viewport above the active composer or
// reasoning picker. Each section already knows how many terminal rows it owns.
type Conversation struct {
	Heading, Status, Rule, Footer         string
	Notices, Messages, Accessories, Input []string
}

// TranscriptFrame reuses the rendered conversation while its rows are unchanged.
type TranscriptFrame struct {
	content           string
	scratch, previous []string
}

func (f *TranscriptFrame) Render(page Conversation, clean func(string) string) string {
	rows := append(f.scratch[:0], page.Heading, "")
	rows = append(rows, page.Notices...)
	rows = append(rows, page.Messages...)
	rows = append(rows, page.Status)
	rows = append(rows, page.Accessories...)
	rows = append(rows, page.Rule)
	rows = append(rows, page.Input...)
	rows = append(rows, page.Rule, page.Footer)
	f.scratch = rows
	if slices.Equal(rows, f.previous) {
		return f.content
	}
	f.previous = append(f.previous[:0], rows...)
	f.content = clean(strings.Join(rows, "\n"))
	return f.content
}
