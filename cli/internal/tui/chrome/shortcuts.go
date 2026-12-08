package chrome

import (
	"slices"
	"strings"

	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/terminalui"
)

type shortcutAction struct {
	name string
	keys []string
}

type shortcutLine struct {
	text                                  string
	action, firstKey, endKey, aliasColumn int
}

// ShortcutMenu shares measured rows between painting, paging, and hit testing.
// Each action occupies one selectable row, with continuation lines when its
// aliases exceed the available width.
type ShortcutMenu struct {
	labels                                            map[string]string
	actions                                           []shortcutAction
	lines                                             []shortcutLine
	selected, first, visible, inner, inset, left, top int
}

func NewShortcutMenu(hints []Hint, selected, offset, width, height int) ShortcutMenu {
	inset, gap := MenuSpacing(width)
	frame := 2 * (1 + inset)
	m := ShortcutMenu{inset: inset, inner: max(1, min(56, width-frame))}
	m.labels = make(map[string]string, len(hints))
	bindings := map[string][]string{}
	primary := map[string]bool{}
	for _, h := range hints {
		m.labels[h.Key] = h.KeyLabel()
		if h.AliasFor == "" {
			primary[h.Key] = true
			continue
		}
		if !slices.Contains(bindings[h.AliasFor], h.Key) {
			bindings[h.AliasFor] = append(bindings[h.AliasFor], h.Key)
		}
	}
	labelWidth := 0
	seen := map[string]bool{}
	for _, h := range hints {
		if h.Key == "" || seen[h.Key] || h.AliasFor != "" && primary[h.AliasFor] {
			continue
		}
		m.actions = append(m.actions, shortcutAction{name: h.Does, keys: append([]string{h.Key}, bindings[h.Key]...)})
		labelWidth = max(labelWidth, ansi.StringWidth(h.Does))
		seen[h.Key] = true
	}
	m.selected = max(-1, min(selected, len(m.actions)-1))
	labelWidth = min(labelWidth, max(1, m.inner/2-2))
	start, end := 0, 0
	for i, a := range m.actions {
		if i == m.selected {
			start = len(m.lines)
		}
		label := ansi.Truncate(a.name, labelWidth, "…")
		column := labelWidth + gap
		line := shortcutLine{action: i, aliasColumn: column, text: DefaultStyles.Faint.Render(label) + strings.Repeat(" ", column-ansi.StringWidth(label))}
		for k, id := range a.keys {
			key := m.labels[id]
			separator := ""
			if k != line.firstKey {
				separator = "  "
			}
			if ansi.StringWidth(line.text)+len(separator)+ansi.StringWidth(key) > m.inner {
				separator = ""
				line.endKey = k
				m.lines = append(m.lines, line)
				line = shortcutLine{action: i, firstKey: k, aliasColumn: 0}
			}
			line.text += separator + DefaultStyles.Prompt.Bold(true).Render(key)
		}
		line.endKey = len(a.keys)
		m.lines = append(m.lines, line)
		if i == m.selected {
			end = len(m.lines)
		}
	}
	m.visible = min(len(m.lines), max(1, height-6))
	m.first = min(max(0, len(m.lines)-m.visible), min(start, max(offset, end-m.visible)))
	m.left = max(0, (width-m.inner-frame)/2) + 1 + inset
	m.top = max(0, (height-min(height, m.visible+6))/2) + 3
	return m
}

func (m ShortcutMenu) Cursor() (selected, offset int) { return m.selected, m.first }
func (m ShortcutMenu) PageSize() int {
	if m.visible == 0 {
		return 1
	}
	return m.lines[m.first+m.visible-1].action - m.lines[m.first].action + 1
}

func (m ShortcutMenu) PrimaryKey() string {
	if m.selected < 0 || len(m.actions) == 0 {
		return ""
	}
	return m.actions[m.selected].keys[0]
}

// Selection identifies a focused command across updates to the active screen.
func (m ShortcutMenu) Selection() Hint {
	if m.selected < 0 {
		return Hint{}
	}
	return Hint{Key: m.PrimaryKey(), Does: m.actions[m.selected].name}
}

func (m ShortcutMenu) IndexOf(h Hint) int {
	return slices.IndexFunc(m.actions, func(a shortcutAction) bool {
		return a.keys[0] == h.Key && a.name == h.Does
	})
}

const (
	runHint   = "enter run"
	closeHint = "esc close"
)

func (m ShortcutMenu) actionHint() string {
	if m.selected < 0 {
		return "↑↓ select"
	}
	return runHint
}

func (m ShortcutMenu) Render(base string, width, height int) string {
	lines := []string{DefaultStyles.Bold.Render("shortcuts"), ""}
	for _, row := range m.lines[m.first : m.first+m.visible] {
		s := ansi.Truncate(row.text, m.inner, "…")
		if row.action == m.selected {
			s = SelectedLine(s, m.inner)
		}
		lines = append(lines, s)
	}
	lines = append(lines, "", DefaultStyles.Muted.Render(ansi.Truncate(m.actionHint()+" · "+closeHint, m.inner, "…")))
	box := PopoverStyle().Width(m.inner+2*(1+m.inset)).Padding(0, m.inset).Render(strings.Join(lines, "\n"))
	return terminalui.Dialog(base, strings.Split(box, "\n"), width, height, DefaultStyles.Decor)
}

// Hit returns a binding and the clicked column within it. Paired labels such
// as ↑↓ use that column to distinguish their two directions.
func (m ShortcutMenu) Hit(x, y int) (label string, col int, dismiss bool) {
	x -= m.left
	y -= m.top
	if x < 0 || x >= m.inner {
		return "", 0, false
	}
	if y == m.visible+1 {
		hintWidth := ansi.StringWidth(m.actionHint())
		if x == m.inner-1 && m.inner < hintWidth+3+len(closeHint) {
			return "", 0, false
		}
		if x < hintWidth {
			return m.PrimaryKey(), 0, false
		}
		return "", 0, x >= hintWidth+3 && x < hintWidth+3+len(closeHint)
	}
	if y < 0 || y >= m.visible {
		return "", 0, false
	}
	line := m.lines[m.first+y]
	if x == m.inner-1 && ansi.StringWidth(line.text) > m.inner {
		return "", 0, false
	}
	keys := m.actions[line.action].keys
	x -= line.aliasColumn
	for _, key := range keys[line.firstKey:line.endKey] {
		w := ansi.StringWidth(m.labels[key])
		if x >= 0 && x < w {
			return key, x, false
		}
		x -= w + 2
	}
	return keys[0], 0, false
}
