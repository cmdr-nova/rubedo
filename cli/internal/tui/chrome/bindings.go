package chrome

import (
	"strings"

	"github.com/charmbracelet/x/ansi"
)

// A paired hint exposes several real inputs in a single compact label.
const (
	VerticalKeys      = "up down"
	HorizontalKeys    = "left right"
	ShiftVerticalKeys = "shift+up shift+down"
	AltVerticalKeys   = "alt+up alt+down"
	TabArrowKeys      = "tab up down"
	TabKeys           = "tab shift+tab"
	PageKeys          = "pgup pgdown"
	NextPreviousKeys  = "ctrl+n ctrl+p"
	PreviousNextKeys  = "ctrl+p ctrl+n"
	BoundaryKeys      = "ctrl+home ctrl+end"
)

type keyPart struct{ label, key string }

var keyParts = map[string][]keyPart{
	"left": {{"←", "left"}}, "right": {{"→", "right"}},
	VerticalKeys:      {{"↑", "up"}, {"↓", "down"}},
	HorizontalKeys:    {{"←", "left"}, {"→", "right"}},
	ShiftVerticalKeys: {{"shift+↑", "shift+up"}, {"↓", "shift+down"}},
	AltVerticalKeys:   {{"alt+↑", "alt+up"}, {"↓", "alt+down"}},
	TabArrowKeys:      {{"tab/", "tab"}, {"↑", "up"}, {"↓", "down"}},
	TabKeys:           {{"tab/", "tab"}, {"shift+tab", "shift+tab"}},
	PageKeys:          {{"pgup/", "pgup"}, {"pgdn", "pgdown"}},
	NextPreviousKeys:  {{"ctrl+n/", "ctrl+n"}, {"p", "ctrl+p"}},
	PreviousNextKeys:  {{"ctrl+p/", "ctrl+p"}, {"n", "ctrl+n"}},
	BoundaryKeys:      {{"ctrl+home/", "ctrl+home"}, {"end", "ctrl+end"}},
}

func (h Hint) KeyLabel() string {
	if h.Label != "" {
		return h.Label
	}
	parts := keyParts[h.Key]
	if len(parts) == 0 {
		return h.Key
	}
	var b strings.Builder
	for _, part := range parts {
		b.WriteString(part.label)
	}
	return b.String()
}

// InputAt resolves a cell in the binding's caption. The description and row
// background use the trailing binding, as on a paired navigation hint.
func (h Hint) InputAt(col int) string {
	parts := keyParts[h.Key]
	if len(parts) == 0 {
		return h.Key
	}
	for _, part := range parts {
		w := ansi.StringWidth(part.label)
		if col >= 0 && col < w {
			return part.key
		}
		col -= w
	}
	return parts[len(parts)-1].key
}
