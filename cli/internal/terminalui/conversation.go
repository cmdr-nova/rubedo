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
	f.scratch = append(f.scratch[:0], page.Heading, "")
	f.scratch = append(f.scratch, page.Notices...)
	f.scratch = append(f.scratch, page.Messages...)
	f.scratch = append(f.scratch, page.Status)
	f.scratch = append(f.scratch, page.Accessories...)
	f.scratch = append(f.scratch, page.Rule)
	f.scratch = append(f.scratch, page.Input...)
	f.scratch = append(f.scratch, page.Rule, page.Footer)
	if slices.Equal(f.scratch, f.previous) {
		return f.content
	}
	f.previous = append(f.previous[:0], f.scratch...)
	f.content = clean(strings.Join(f.scratch, "\n"))
	return f.content
}
