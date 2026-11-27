package tui

import (
	"albedo/cli/internal/terminalui"
	"slices"
	"strings"

	"albedo/cli/internal/pickersearch"
	"albedo/cli/internal/tui/chrome"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// listEntry is one entry of a list screen: how it draws, what the filter
// matches, and what its detail pane says.
type listEntry struct {
	key          string // names the row across reloads, so the cursor stays on it
	group        string // sections of one group sit together under its heading
	section      string // rows of one section sit together under its rule
	leadAction   chrome.Hint
	lead         string                             // styled state before the name, padded to the widest
	name         string                             // what the filter underlines
	desc         string                             // faint after the name, and searched
	tag          string                             // styled, at the right edge
	selTag       string                             // replaces tag while selected, when set
	parent       string                             // key of the row this one sits under; the section counts them once
	detail       func(width int) []string           // the pane's lines; nil leaves it blank
	draw         func(width int, hits []int) string // optional row contents, without selection
	search       []string
	scopeActions bool
	heading      bool // selectable heading for a foldable group
	hidden       bool // hidden only while the filter is empty
	faint        bool // a row that is done with, drawn faint unless selected
}

type listShown struct {
	hits []int
	row  int
}

// listView is the state every list screen shares: a filter that is always
// live, the rows it leaves, the cursor, and how they draw. Keys that move
// or type belong to it; keys that act on a row belong to the screen, which
// asks for them first. Actions are therefore never bare letters.
type listView struct {
	pick   *terminalui.RowPick
	layout *listLayout
	rows   []listEntry
	shown  []listShown
	// Empty is said when there are no rows at all.
	Empty      string
	groupTitle func(group string, width int) string
	// sectionTitle draws a section's rule in place of sectionRule.
	sectionTitle func(section string, width int) string
	input        textinput.Model
	Cursor       int
	height       int
}

// newFilter is a focused search field.
func newFilter(placeholder string) textinput.Model {
	input := chrome.NewField()
	input.Placeholder = placeholder
	st := input.Styles()
	st.Focused.Placeholder, st.Blurred.Placeholder = chrome.DefaultStyles.Faint, chrome.DefaultStyles.Faint
	input.SetStyles(st)
	input.Focus()
	return input
}

func newListView(placeholder string) listView {
	return listView{input: newFilter(placeholder)}
}

func (l *listView) setSize(width, height int) {
	l.input.SetWidth(max(1, width-6))
	l.height = height
}

// setRows replaces the rows and filters them again, keeping the cursor on
// its row when that is still shown.
func (l *listView) setRows(rows []listEntry) {
	keep := ""
	if r, ok := l.highlighted(); ok {
		keep = r.key
	}
	l.rows = rows
	l.refilter(keep)
}

// refilter ranks the rows against the filter. Rows rank within their
// section, sections within their group by their best row, and groups by
// their best section; an empty filter keeps the order the rows came in.
func (l *listView) refilter(keep string) {
	words := pickersearch.Words(l.input.Value())
	type scored struct {
		shown listShown
		rank  pickersearch.Rank
	}
	type bucket struct{ group, section string }
	var order []bucket
	buckets := map[bucket][]scored{}
	for i, r := range l.rows {
		if r.heading {
			if len(words) == 0 {
				b := bucket{r.group, r.section}
				order = append(order, b)
				buckets[b] = []scored{{shown: listShown{row: i}}}
			}
			continue
		}
		if r.hidden && len(words) == 0 {
			continue
		}
		rank, hits, ok := pickersearch.Match(words, append([]string{r.name, r.desc}, r.search...)...)
		if !ok {
			continue
		}
		b := bucket{r.group, r.section}
		if _, seen := buckets[b]; !seen {
			order = append(order, b)
		}
		buckets[b] = append(buckets[b], scored{listShown{row: i, hits: hits}, rank})
	}
	if len(words) > 0 {
		for _, g := range buckets {
			slices.SortStableFunc(g, func(a, b scored) int { return b.rank.Compare(a.rank) })
		}
		slices.SortStableFunc(order, func(a, b bucket) int { return buckets[b][0].rank.Compare(buckets[a][0].rank) })
	}
	// A group stands where its best section stands, its other sections after.
	var groups []string
	sections := map[string][]bucket{}
	for _, b := range order {
		if _, seen := sections[b.group]; !seen {
			groups = append(groups, b.group)
		}
		sections[b.group] = append(sections[b.group], b)
	}
	// Foldable headings stay with matching children; closed groups remain browsable.
	for i, r := range l.rows {
		if !r.heading || len(words) == 0 {
			continue
		}
		b := bucket{r.group, r.section}
		if _, exists := buckets[b]; !exists {
			continue
		}
		buckets[b] = append([]scored{{shown: listShown{row: i}}}, buckets[b]...)
	}
	l.shown = l.shown[:0]
	for _, group := range groups {
		for _, b := range sections[group] {
			for _, s := range buckets[b] {
				l.shown = append(l.shown, s.shown)
			}
		}
	}
	l.layout = &listLayout{}
	l.Cursor = max(0, slices.IndexFunc(l.shown, func(s listShown) bool { return l.rows[s.row].key == keep }))
	if keep == "" && len(words) > 0 && len(l.shown) > 1 && l.rows[l.shown[0].row].heading {
		l.Cursor = 1
	}
}

func (l listView) highlighted() (listEntry, bool) {
	if l.Cursor < 0 || l.Cursor >= len(l.shown) {
		return listEntry{}, false
	}
	return l.rows[l.shown[l.Cursor].row], true
}

func (l *listView) move(by int) {
	l.Cursor = min(max(l.Cursor+by, 0), max(0, len(l.shown)-1))
}

// update takes the keys that move through the list and everything else
// into the filter.
func (l *listView) update(msg tea.Msg) tea.Cmd {
	if key, ok := msg.(tea.KeyPressMsg); ok {
		page := max(1, l.height/2)
		if by, moves := map[string]int{"up": -1, "ctrl+p": -1, "down": 1, "ctrl+n": 1, "pgup": -page, "pgdown": page}[key.String()]; moves {
			l.move(by)
			return nil
		}
	}
	before := l.input.Value()
	var cmd tea.Cmd
	l.input, cmd = l.input.Update(msg)
	if l.input.Value() != before {
		l.refilter("")
	}
	return cmd
}

func (l listView) filterLine() string { return chrome.PromptLead() + l.input.View() }

// frame is the screen's layout around this list and the highlighted row's
// detail.
func (l listView) frame(title, right, footer string) terminalui.Page {
	l.pick = &terminalui.RowPick{}
	f := terminalui.Page{Pick: l.pick, Title: title, Meta: right, Filter: l.filterLine(), List: l.list, Footer: footer}
	if len(l.shown) > 0 {
		f.Detail = l.pane
	}
	return f
}

// list draws the rows under their group headings and section rules at
// exactly width × height.
func (l listView) list(width, height int) []string {
	if len(l.shown) == 0 {
		note := []string{"no matches"}
		if len(l.rows) == 0 {
			note = svWrap(l.Empty, max(1, width-3), height)
		}
		for i, line := range note {
			note[i] = chrome.DefaultStyles.Faint.Render("  " + line)
		}
		return scrollWindow(note, -1, width, height)
	}
	layout := l.layout
	if layout == nil {
		layout = &listLayout{}
	}
	compact := height < 10
	if !layout.ready || width != layout.width || compact != layout.compact {
		*layout = l.measureList(width, compact)
	}
	lines := layout.index.Window(l.Cursor, height, chrome.DefaultStyles.Faint.Render("   ···"), func(i int, selected bool) string {
		return l.row(l.shown[i], selected, width, layout.lead, layout.name)
	}, l.pick)
	if p := l.pick; p != nil && p.Found && p.Steps == 0 {
		r := l.rows[l.shown[l.Cursor].row]
		x := p.Point.X - p.Bounds.Min.X - 2
		action := chrome.Hint{}
		if x >= 0 && x < ansi.StringWidth(r.lead) {
			action = r.leadAction
		}
		if r.scopeActions {
			action = shelfAction(x, max(1, width-3))
		}
		p.Action, p.Description = action.Key, action.Does
	}
	for i, line := range lines {
		lines[i] = chrome.Fit(line, width)
	}
	return lines
}

type listLayout struct {
	index             terminalui.ListIndex
	width, lead, name int
	compact, ready    bool
}

// A new query or listing replaces this index; moving the cursor paints only
// the visible rows. Resizing updates column widths and section headings.
func (l listView) measureList(width int, compact bool) listLayout {
	layout := listLayout{ready: true, width: width, compact: compact}
	tag := 0
	described := false
	for start := 0; start < len(l.shown); {
		first := l.rows[l.shown[start].row]
		newGroup := start == 0 || first.group != l.rows[l.shown[start-1].row].group
		if newGroup && first.group != "" {
			layout.index.Gap()
			heading := chrome.GroupHeading
			if l.groupTitle != nil {
				heading = l.groupTitle
			}
			if title := heading(first.group, width); title != "" {
				layout.index.Heading(title)
			}
		}
		end := start
		parents := map[string]struct{}{}
		roots := 0
		for end < len(l.shown) {
			r := l.rows[l.shown[end].row]
			if r.group != first.group || r.section != first.section {
				break
			}
			if r.parent != "" {
				parents[r.parent] = struct{}{}
			} else {
				roots++
			}
			layout.lead = max(layout.lead, ansi.StringWidth(r.lead))
			layout.name = max(layout.name, ansi.StringWidth(r.name))
			tag = max(tag, ansi.StringWidth(r.selTag), ansi.StringWidth(r.tag))
			described = described || r.desc != ""
			end++
		}
		if first.section != "" {
			if !compact && (!newGroup || first.group == "") {
				layout.index.Gap()
			}
			var title string
			if l.sectionTitle != nil {
				title = l.sectionTitle(first.section, width)
			} else {
				for _, item := range l.shown[start:end] {
					r := l.rows[item.row]
					if r.parent == "" {
						delete(parents, r.key)
					}
				}
				title = chrome.SectionRule(first.section, roots+len(parents), width)
			}
			layout.index.Heading(title)
		}
		for _, item := range l.shown[start:end] {
			layout.index.Item(l.rows[item.row].heading)
		}
		start = end
	}
	if described {
		layout.name = min(layout.name, max(12, width/3))
	} else {
		layout.name = min(layout.name, max(1, width-layout.lead-6-tag))
	}
	return layout
}

func (l listView) row(s listShown, selected bool, width, leadW, nameW int) string {
	r := l.rows[s.row]
	if r.draw != nil {
		bar := " "
		if selected {
			bar = chrome.SelectBar()
		}
		line := bar + " " + r.draw(max(1, width-3), s.hits)
		if selected {
			return chrome.SelectedLine(line, width)
		}
		return line
	}
	bar, nameStyle, tag := " ", lipgloss.NewStyle(), r.tag
	switch {
	case selected:
		bar, nameStyle = chrome.SelectBar(), chrome.DefaultStyles.Bold
		if r.selTag != "" {
			tag = r.selTag
		}
	case r.faint:
		nameStyle = chrome.DefaultStyles.Faint
	}
	line := bar + " "
	if leadW > 0 {
		line += r.lead + strings.Repeat(" ", leadW-ansi.StringWidth(r.lead)+2)
	}
	line += markedCell(r.name, s.hits, nameW, nameStyle)
	room := width - ansi.StringWidth(line) - 3
	if tag != "" {
		room -= ansi.StringWidth(tag) + 2
	}
	if r.desc != "" && room >= 4 {
		line += chrome.DefaultStyles.Faint.Render("  " + ansi.Truncate(r.desc, room, "…"))
	}
	if tag != "" {
		line += strings.Repeat(" ", max(2, width-ansi.StringWidth(line)-ansi.StringWidth(tag)-1)) + tag
	}
	if selected {
		return chrome.SelectedLine(line, width)
	}
	return line
}

// pane is the highlighted row's detail at exactly width × height.
func (l listView) pane(width, height int) []string {
	if r, ok := l.highlighted(); ok && r.detail != nil {
		return detailPane(r.detail)(width, height)
	}
	return paneBox(nil, max(1, width-2), width, height)
}

// detailPane draws detail lines as a pane at exactly width × height.
func detailPane(detail func(width int) []string) func(width, height int) []string {
	return func(width, height int) []string {
		inner := max(1, width-2)
		return paneBox(detail(inner), inner, width, height)
	}
}

// paneTitle opens a detail pane: the name in bold, a description under it,
// and a rule.
func paneTitle(name, description string, width int) []string {
	var lines []string
	for _, l := range svWrap(name, width, 2) {
		lines = append(lines, chrome.DefaultStyles.Bold.Render(l))
	}
	for _, l := range svWrap(description, width, 3) {
		if l != "" {
			lines = append(lines, chrome.DefaultStyles.Muted.Render(l))
		}
	}
	return append(lines, chrome.DefaultStyles.Decor.Render(strings.Repeat("─", width)))
}

// factLabelW is the label column of a detail pane's facts.
const factLabelW = 11

// factRows is one labelled fact of a detail pane; a long value wraps under
// itself.
func factRows(label, value string, width int) []string {
	var lines []string
	for i, l := range svWrap(value, max(1, width-factLabelW), 4) {
		cell := strings.Repeat(" ", factLabelW)
		if i == 0 {
			cell = chrome.DefaultStyles.Muted.Render(chrome.Cell(label, factLabelW, false))
		}
		lines = append(lines, cell+l)
	}
	return lines
}

// paneNote is faint explanatory text at the foot of a detail pane.
func paneNote(text string, width int) []string {
	var lines []string
	for _, l := range svWrap(text, width, 6) {
		lines = append(lines, chrome.DefaultStyles.Faint.Render(l))
	}
	return lines
}
