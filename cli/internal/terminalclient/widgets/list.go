package widgets

import (
	"slices"
	"strings"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalui/pickersearch"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// ListRow is one entry of a list screen: how it draws, what the filter
// matches, and what its detail pane says.
type ListRow struct {
	Key        string // names the row across reloads, so the cursor stays on it
	Group      string // sections of one group sit together under its heading
	Section    string // rows of one section sit together under its rule
	LeadAction chrome.Hint
	Lead       string                             // styled state before the name, padded to the widest
	Name       string                             // what the filter underlines
	Desc       string                             // faint after the name, and searched
	Tag        string                             // styled, at the right edge
	SelTag     string                             // replaces tag while selected, when set
	Parent     string                             // key of the row this one sits under; the section counts them once
	Detail     func(width int) []string           // the pane's lines; nil leaves it blank
	Draw       func(width int, hits []int) string // optional row contents, without selection
	Search     []string
	ActionAt   func(x, width int) chrome.Hint
	Heading    bool // selectable heading for a foldable group
	Hidden     bool // hidden only while the filter is empty
	Faint      bool // a row that is done with, drawn faint unless selected
}

type listShown struct {
	hits []int
	row  int
}

// ListView is the state every list screen shares: a filter that is always
// live, the rows it leaves, the cursor, and how they draw. Keys that move
// or type belong to it; keys that act on a row belong to the screen, which
// asks for them first. Actions are therefore never bare letters.
type ListView struct {
	layout     *listLayout
	rows       []ListRow
	shown      []listShown
	GroupTitle func(group string, width int) string
	// SectionTitle draws a section's rule in place of sectionRule.
	SectionTitle func(section string, width int) string
	input        textinput.Model
	Cursor       int
	height       int
}

func NewListView(placeholder string) ListView {
	return ListView{input: NewFilter(placeholder)}
}

func (l *ListView) SetListSize(width, height int) {
	l.input.SetWidth(max(1, width-6))
	l.height = height
}

// SetRows replaces the rows and filters them again, keeping the cursor on
// its row when that is still shown.
func (l *ListView) SetRows(rows []ListRow) {
	keep := ""
	if r, ok := l.HighlightedListRow(); ok {
		keep = r.Key
	}
	l.rows = rows
	l.Refilter(keep)
}

// FocusKey moves the cursor only if the requested row is currently visible.
func (l *ListView) FocusKey(key string) bool {
	if i := slices.IndexFunc(l.shown, func(s listShown) bool { return l.rows[s.row].Key == key }); i >= 0 {
		l.Cursor = i
		return true
	}
	return false
}

// RevealKey clears a hiding filter before focusing the requested row.
func (l *ListView) RevealKey(key string) {
	if l.FocusKey(key) {
		return
	}
	l.input.SetValue("")
	l.Refilter(key)
}

func (l *ListView) AtLastRow() bool       { return l.Cursor >= len(l.shown)-1 }
func (l *ListView) HasMultipleRows() bool { return len(l.rows) > 1 }
func (l *ListView) HasVisibleRows() bool  { return len(l.shown) > 0 }

func (l *ListView) ReplaceRows(rows []ListRow, keep string) {
	l.rows = rows
	l.Refilter(keep)
}

func (l *ListView) UpdateListFilter(msg tea.Msg) (tea.Cmd, bool) {
	before := l.input.Value()
	cmd := l.UpdateList(msg)
	return cmd, before != l.input.Value()
}

func (l *ListView) ClearFilter(keep string) {
	l.input.SetValue("")
	l.Refilter(keep)
}

// SetFilter replaces the query and recomputes visible rows.
func (l *ListView) SetFilter(query string) {
	l.input.SetValue(query)
	l.Refilter("")
}

func (l *ListView) FilterText() string { return l.input.Value() }

// VisibleRows returns the filtered rows in display order.
func (l *ListView) VisibleRows() []ListRow {
	rows := make([]ListRow, 0, len(l.shown))
	for _, shown := range l.shown {
		rows = append(rows, l.rows[shown.row])
	}
	return rows
}

// InheritFilter keeps the editing position while rebuilding a screen's rows.
func (l *ListView) InheritFilter(previous ListView, keep string) {
	l.input = previous.input
	l.Refilter(keep)
}

type listScored struct {
	shown listShown
	rank  pickersearch.Rank
}

type listBucket struct{ group, section string }

// Refilter ranks the rows against the filter. Rows rank within their
// section, sections within their group by their best row, and groups by
// their best section; an empty filter keeps the order the rows came in.
func (l *ListView) Refilter(keep string) {
	words := pickersearch.Words(l.input.Value())
	order, buckets := l.collectBuckets(words)
	if len(words) > 0 {
		for _, entries := range buckets {
			slices.SortStableFunc(entries, func(a, b listScored) int { return b.rank.Compare(a.rank) })
		}
		slices.SortStableFunc(order, func(a, b listBucket) int { return buckets[b][0].rank.Compare(buckets[a][0].rank) })
		l.attachMatchingHeadings(buckets)
	}
	l.flattenBuckets(order, buckets)
	l.layout = &listLayout{}
	l.Cursor = max(0, slices.IndexFunc(l.shown, func(s listShown) bool { return l.rows[s.row].Key == keep }))
	if keep == "" && len(words) > 0 && len(l.shown) > 1 && l.rows[l.shown[0].row].Heading {
		l.Cursor = 1
	}
}

func (l *ListView) collectBuckets(words []string) ([]listBucket, map[listBucket][]listScored) {
	var order []listBucket
	buckets := map[listBucket][]listScored{}
	for i, entry := range l.rows {
		if entry.Heading {
			if len(words) == 0 {
				bucket := listBucket{entry.Group, entry.Section}
				order = append(order, bucket)
				buckets[bucket] = []listScored{{shown: listShown{row: i}}}
			}
			continue
		}
		if entry.Hidden && len(words) == 0 {
			continue
		}
		rank, hits, ok := pickersearch.Match(words, append([]string{entry.Name, entry.Desc}, entry.Search...)...)
		if !ok {
			continue
		}
		bucket := listBucket{entry.Group, entry.Section}
		if _, seen := buckets[bucket]; !seen {
			order = append(order, bucket)
		}
		buckets[bucket] = append(buckets[bucket], listScored{listShown{row: i, hits: hits}, rank})
	}
	return order, buckets
}

// Foldable headings stay with matching children; closed groups remain browsable.
func (l *ListView) attachMatchingHeadings(buckets map[listBucket][]listScored) {
	for i, entry := range l.rows {
		if !entry.Heading {
			continue
		}
		bucket := listBucket{entry.Group, entry.Section}
		if _, exists := buckets[bucket]; !exists {
			continue
		}
		buckets[bucket] = append([]listScored{{shown: listShown{row: i}}}, buckets[bucket]...)
	}
}

func (l *ListView) flattenBuckets(order []listBucket, buckets map[listBucket][]listScored) {
	// A group stands where its best section stands, its other sections after.
	var groups []string
	sections := map[string][]listBucket{}
	for _, bucket := range order {
		if _, seen := sections[bucket.group]; !seen {
			groups = append(groups, bucket.group)
		}
		sections[bucket.group] = append(sections[bucket.group], bucket)
	}
	l.shown = l.shown[:0]
	for _, group := range groups {
		for _, bucket := range sections[group] {
			for _, item := range buckets[bucket] {
				l.shown = append(l.shown, item.shown)
			}
		}
	}
}

func (l *ListView) HighlightedListRow() (ListRow, bool) {
	if l.Cursor < 0 || l.Cursor >= len(l.shown) {
		return ListRow{}, false
	}
	return l.rows[l.shown[l.Cursor].row], true
}

func (l *ListView) MoveListCursor(by int) {
	l.Cursor = min(max(l.Cursor+by, 0), max(0, len(l.shown)-1))
}

// UpdateList takes the keys that move through the list and everything else
// into the filter.
func (l *ListView) UpdateList(msg tea.Msg) tea.Cmd {
	if key, ok := msg.(tea.KeyPressMsg); ok {
		page := max(1, l.height/2)
		if by, moves := map[string]int{"up": -1, "ctrl+p": -1, "down": 1, "ctrl+n": 1, "pgup": -page, "pgdown": page}[key.String()]; moves {
			l.MoveListCursor(by)
			return nil
		}
	}
	before := l.input.Value()
	var cmd tea.Cmd
	l.input, cmd = l.input.Update(msg)
	if l.input.Value() != before {
		l.Refilter("")
	}
	return cmd
}

func (l *ListView) CompactFilter() bool {
	return len(l.rows) < 10 && l.input.Value() == ""
}

// Resting hides the filter cursor for the duration of a modal prompt.
func (l *ListView) Resting() ListView {
	view := *l
	view.input.Blur()
	return view
}

func (l *ListView) FilterLine() string { return chrome.PromptLead() + l.input.View() }

// ListFrame is the screen's layout around this list and the highlighted row's
// detail.
func (l *ListView) ListFrame(title, right, footer, empty string) terminalui.Page {
	pick := &terminalui.RowPick{}
	f := terminalui.Page{Pick: pick, Title: title, Meta: right, Filter: l.FilterLine(), Footer: footer}
	f.List = func(w, h int) []string { return l.RenderList(w, h, empty, pick) }
	if len(l.shown) > 0 {
		f.Detail = l.pane
	}
	return f
}

// RenderList draws the rows under their group headings and section rules at
// exactly width × height.
func (l *ListView) RenderList(width, height int, empty string, pick *terminalui.RowPick) []string {
	if len(l.shown) == 0 {
		note := []string{"no matches"}
		if len(l.rows) == 0 {
			note = WrapText(empty, max(1, width-3), height)
		}
		for i, line := range note {
			note[i] = chrome.DefaultStyles.Faint.Render("  " + line)
		}
		return ScrollWindow(note, -1, width, height)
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
	}, pick)
	if p := pick; p != nil {
		r := l.rows[l.shown[l.Cursor].row]
		p.SelectedAction = func(x int) (string, string) {
			x -= 2
			action := chrome.Hint{}
			if x >= 0 && x < ansi.StringWidth(r.Lead) {
				action = r.LeadAction
			}
			if r.ActionAt != nil {
				action = r.ActionAt(x, max(1, width-3))
			}
			return action.Key, action.Does
		}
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
func (l *ListView) measureList(width int, compact bool) listLayout {
	layout := listLayout{ready: true, width: width, compact: compact}
	tag := 0
	described := false
	for start := 0; start < len(l.shown); {
		first := l.rows[l.shown[start].row]
		newGroup := start == 0 || first.Group != l.rows[l.shown[start-1].row].Group
		if newGroup && first.Group != "" {
			l.appendGroupHeading(&layout, first.Group, width)
		}
		end, count := l.measureSection(start, first, &layout, &tag, &described)
		if first.Section != "" {
			l.appendSectionHeading(&layout, first, count, width, compact, newGroup)
		}
		for _, item := range l.shown[start:end] {
			layout.index.Item(l.rows[item.row].Heading)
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

func (l *ListView) appendGroupHeading(layout *listLayout, group string, width int) {
	layout.index.Gap()
	heading := chrome.GroupHeading
	if l.GroupTitle != nil {
		heading = l.GroupTitle
	}
	if title := heading(group, width); title != "" {
		layout.index.Heading(title)
	}
}

func (l *ListView) measureSection(start int, first ListRow, layout *listLayout, tag *int, described *bool) (int, int) {
	end := start
	parents := map[string]struct{}{}
	roots := 0
	for end < len(l.shown) {
		entry := l.rows[l.shown[end].row]
		if entry.Group != first.Group || entry.Section != first.Section {
			break
		}
		if entry.Parent != "" {
			parents[entry.Parent] = struct{}{}
		} else {
			roots++
		}
		layout.lead = max(layout.lead, ansi.StringWidth(entry.Lead))
		layout.name = max(layout.name, ansi.StringWidth(entry.Name))
		*tag = max(*tag, ansi.StringWidth(entry.SelTag), ansi.StringWidth(entry.Tag))
		*described = *described || entry.Desc != ""
		end++
	}
	if l.SectionTitle == nil && first.Section != "" {
		for _, item := range l.shown[start:end] {
			entry := l.rows[item.row]
			if entry.Parent == "" {
				delete(parents, entry.Key)
			}
		}
	}
	return end, roots + len(parents)
}

func (l *ListView) appendSectionHeading(layout *listLayout, first ListRow, count, width int, compact, newGroup bool) {
	if !compact && (!newGroup || first.Group == "") {
		layout.index.Gap()
	}
	var title string
	if l.SectionTitle != nil {
		title = l.SectionTitle(first.Section, width)
	} else {
		title = chrome.SectionRule(first.Section, count, width)
	}
	layout.index.Heading(title)
}

func (l *ListView) row(s listShown, selected bool, width, leadW, nameW int) string {
	r := l.rows[s.row]
	if r.Draw != nil {
		bar := " "
		if selected {
			bar = chrome.SelectBar()
		}
		line := bar + " " + r.Draw(max(1, width-3), s.hits)
		if selected {
			return chrome.SelectedLine(line, width)
		}
		return line
	}
	bar, nameStyle, tag := " ", lipgloss.NewStyle(), r.Tag
	switch {
	case selected:
		bar, nameStyle = chrome.SelectBar(), chrome.DefaultStyles.Bold
		if r.SelTag != "" {
			tag = r.SelTag
		}
	case r.Faint:
		nameStyle = chrome.DefaultStyles.Faint
	}
	line := bar + " "
	if leadW > 0 {
		line += r.Lead + strings.Repeat(" ", leadW-ansi.StringWidth(r.Lead)+2)
	}
	line += MarkedCell(r.Name, s.hits, nameW, nameStyle)
	room := width - ansi.StringWidth(line) - 3
	if tag != "" {
		room -= ansi.StringWidth(tag) + 2
	}
	if r.Desc != "" && room >= 4 {
		line += chrome.DefaultStyles.Faint.Render("  " + ansi.Truncate(r.Desc, room, "…"))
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
func (l *ListView) pane(width, height int) []string {
	if r, ok := l.HighlightedListRow(); ok && r.Detail != nil {
		return DetailPane(r.Detail)(width, height)
	}
	return PaneBox(nil, max(1, width-2), width, height)
}
