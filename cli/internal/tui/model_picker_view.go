package tui

import (
	"cmp"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

	"charm.land/bubbles/v2/textinput"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// modelColumns are the widths every listed row shares, so the effort ladders
// line up.
type modelColumns struct{ name, slots, label, tag int }

func (c modelColumns) cluster() int {
	switch {
	case c.slots == 0:
		return 0
	case c.label == 0:
		return c.slots + 4
	}
	return c.slots + 5 + c.label
}

func (r modelRow) displayName() string {
	if r.cyberAccess == "daybreak_blue" {
		return modelLabel(r.model) + " · Daybreak Blue"
	}
	return modelLabel(r.model)
}

func (m *ModelPickerModel) layout(width int) modelColumns {
	var c modelColumns
	for _, r := range m.rows {
		if r.typed {
			continue
		}
		c.name = max(c.name, ansi.StringWidth(r.displayName()))
		c.slots = max(c.slots, len(effortSteps(r.model.Efforts)))
		for _, level := range m.effortLevelsFor(r) {
			c.label = max(c.label, ansi.StringWidth(effortChoiceLabel(level)))
		}
		c.tag = max(c.tag, ansi.StringWidth(m.tag(r)))
	}
	room := width - modelRowPrefix - 1
	if c.tag > 0 {
		room -= c.tag + 2
	}
	// Narrow rows shorten names first, then drop the label, then the ladder.
	longest := c.name
	over := func() bool { return c.name+min(c.cluster(), 1)*2+c.cluster() > room }
	fit := func() { c.name = min(longest, max(min(longest, 16), room-min(c.cluster(), 1)*2-c.cluster())) }
	if over() {
		fit()
	}
	if over() {
		c.label = 0
		fit()
	}
	if over() {
		c.slots = 0
	}
	c.name = max(1, min(c.name, room))
	return c
}

// tag names a listed row's standing: the session's model, or the model the
// profile opens new sessions with.
func (m *ModelPickerModel) tag(r modelRow) string {
	switch {
	case r.typed:
		return ""
	case r.profile == m.Profile && r.model.ID == m.Model && r.cyberAccess == m.CyberAccess:
		return "current"
	case r.cyberAccess == "" && r.model.ID == m.catalog(r.profile).settings.Model:
		return "default"
	}
	return ""
}

func (m *ModelPickerModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *ModelPickerModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := cmp.Or(m.Width, 80)
	pick := &terminalui.RowPick{}
	f := terminalui.Page{
		Pick:   pick,
		Title:  chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/model"),
		Meta:   m.selection(),
		Filter: chrome.PromptLead() + m.search.View(),
		List:   func(w, h int) []string { return m.list(w, h, pick) },
		Detail: m.details,
		Footer: m.footer(render, width),
	}
	if r, ok := m.highlighted(); ok {
		f.Summary = m.summary(r)
	}
	return f
}

// selection is the session's profile, model and effort for the title.
func (m *ModelPickerModel) selection() string {
	label := m.Model
	modelDefault := ""
	for _, model := range m.catalog(m.Profile).models {
		if model.ID == m.Model {
			label = modelLabel(model)
			modelDefault = model.DefaultEffort
			break
		}
	}
	if m.CyberAccess == "daybreak_blue" {
		label += " · Daybreak Blue (current)"
	}
	model := chrome.DefaultStyles.Muted.Render(label)
	if m.Effort != "" {
		profile := ""
		if effort := m.catalog(m.Profile).settings.Effort; effort != nil {
			profile = *effort
		}
		model += chrome.DefaultStyles.Faint.Render(levelJoin() + reasoningValue(m.Effort, modelDefault, profile))
	}
	selection := chrome.DefaultStyles.Faint.Render(m.Profile) + chrome.DefaultStyles.Decor.Render(" · ") + model
	// Keep the current model visible when its display name and effective level
	// leave no room for the profile beside the screen title.
	available := max(0, cmp.Or(m.Width, 80)-ansi.StringWidth(chrome.Brand("albedo")+" /model")-4)
	if ansi.StringWidth(selection) > available {
		return ansi.Truncate(model, available, "…")
	}
	return selection
}

// list renders the rows grouped by profile at exactly width × height.
func (m *ModelPickerModel) list(width, height int, pick *terminalui.RowPick) []string {
	cols := m.layout(width)
	// Rules and notes are drawn here; a model row only once it shows.
	type line struct {
		text string
		row  int
	}
	var all []line
	selectedAt := -1
	note := func(text string) { all = append(all, line{text: text, row: -1}) }
	section := func(label string, count int) {
		if len(all) > 0 && height >= 10 {
			note("")
		}
		note(chrome.SectionRule(label, count, width))
	}
	add := func(i int) {
		if i == m.cursor {
			selectedAt = len(all)
		}
		all = append(all, line{row: i})
	}

	i := 0
	for i < len(m.rows) && !m.rows[i].typed {
		start, profile := i, m.rows[i].profile
		for i < len(m.rows) && !m.rows[i].typed && m.rows[i].profile == profile {
			i++
		}
		section(profile, i-start)
		for j := start; j < i; j++ {
			add(j)
		}
		switch c := m.catalog(profile); {
		case c.loading:
			note(chrome.DefaultStyles.Faint.Render("  listing models…"))
		case c.failed:
			note(chrome.DefaultStyles.Faint.Render("  Could not list models. Type a model ID to continue."))
		}
	}
	if i < len(m.rows) {
		section("as typed", len(m.rows)-i)
		for ; i < len(m.rows); i++ {
			add(i)
		}
	}
	if len(m.rows) == 0 {
		note(chrome.DefaultStyles.Faint.Render("  no models match"))
	}
	return drawWindow(len(all), func(i int) string {
		l := all[i]
		if l.row < 0 {
			return l.text
		}
		pick.Row(i-windowStart(len(all), selectedAt, height), l.row, m.cursor)
		return m.row(m.rows[l.row], l.row == m.cursor, width, cols)
	}, selectedAt, width, height)
}

func (m *ModelPickerModel) row(r modelRow, selected bool, width int, cols modelColumns) string {
	bar, nameStyle := " ", lipgloss.NewStyle()
	if selected {
		bar, nameStyle = chrome.SelectBar(), chrome.DefaultStyles.Bold
	}
	line := bar + " "
	if r.typed {
		line += nameStyle.Render(ansi.Truncate(r.model.ID, max(1, width/2), "…")) + chrome.DefaultStyles.Faint.Render("  on "+r.profile)
	} else {
		line += markedCell(r.displayName(), r.hits, cols.name, nameStyle)
		if cols.cluster() > 0 {
			line += "  " + m.ladder(r, selected, cols)
		}
		if tag := m.tag(r); tag != "" {
			style := chrome.DefaultStyles.Faint
			if tag == "current" {
				style = chrome.DefaultStyles.Success
			}
			line += strings.Repeat(" ", max(2, width-ansi.StringWidth(line)-ansi.StringWidth(tag)-1)) + style.Render(tag)
		}
	}
	if selected {
		return chrome.SelectedLine(line, width)
	}
	return line
}

// markedCell fits s to width like svCell and draws the characters at hits in
// the prompt color, so a search shows what it matched.
func markedCell(s string, hits []int, width int, base lipgloss.Style) string {
	if width <= 0 {
		return ""
	}
	plain := ansi.Truncate(s, width, "…")
	kept := len(plain)
	if plain != s {
		kept -= len("…")
	}
	hit := chrome.DefaultStyles.Prompt.Inherit(base)
	var b strings.Builder
	start, marked := 0, false
	flush := func(end int) {
		if end > start {
			style := base
			if marked {
				style = hit
			}
			b.WriteString(style.Render(plain[start:end]))
		}
	}
	for i := range plain {
		if m := i < kept && slices.Contains(hits, i); m != marked {
			flush(i)
			start, marked = i, m
		}
	}
	flush(len(plain))
	return b.String() + strings.Repeat(" ", max(0, width-ansi.StringWidth(plain)))
}

// ladder draws a row's effort as squares filling toward the highest level,
// with arrows on the selected row where there is a level to step to.
func (m *ModelPickerModel) ladder(r modelRow, selected bool, cols modelColumns) string {
	levels := r.model.Efforts
	if len(levels) == 0 {
		return strings.Repeat(" ", cols.cluster())
	}
	effort := m.effort(r)
	steps := effortSteps(levels)
	filled := slices.Index(steps, reasoningEffort(effort, r.model.DefaultEffort, m.rowProfileEffort(r))) + 1
	var squares strings.Builder
	for i := range cols.slots {
		switch {
		case i >= len(steps):
			squares.WriteByte(' ')
		case i >= filled:
			squares.WriteString(chrome.DefaultStyles.Decor.Render("▱"))
		case selected:
			squares.WriteString(chrome.BrandInk(float64(i) / float64(max(1, len(steps)-1))).Render("▰"))
		default:
			squares.WriteString(chrome.DefaultStyles.Muted.Render("▰"))
		}
	}
	arrow := func(glyph string, open bool) string {
		if !selected {
			return " "
		}
		if open {
			return chrome.DefaultStyles.Muted.Render(glyph)
		}
		return chrome.DefaultStyles.Decor.Render(glyph)
	}
	choices := m.effortLevelsFor(r)
	primary := reasoningEffort(effort, r.model.DefaultEffort, m.rowProfileEffort(r))
	if primary == "" {
		primary = "inherit"
	}
	at := slices.Index(choices, primary)
	out := arrow("‹", at > 0) + " " + squares.String() + " " + arrow("›", at < len(choices)-1)
	if cols.label > 0 {
		label := chrome.DefaultStyles.Faint
		if selected {
			label = lipgloss.NewStyle()
		}
		out += " " + label.Render(chrome.Cell(m.effortDescription(r), cols.label, false))
	}
	return out
}

// facts are what the catalog knows about a row's model, as label and value.
func (m *ModelPickerModel) facts(r modelRow) [][2]string {
	var facts [][2]string
	switch label := strings.TrimSpace(r.model.Label); {
	case label == "" || label == r.model.ID:
	case prefs.Names == namesIDs:
		facts = append(facts, [2]string{"name", label})
	default:
		facts = append(facts, [2]string{"model id", r.model.ID})
	}
	if r.model.Context > 0 {
		facts = append(facts, [2]string{"context", compactTokens(m.window(r)) + " tokens"})
	}
	if raisable(r.model) {
		state := chrome.DefaultStyles.Faint.Render("default") + chrome.DefaultStyles.Decor.Render(" · ") +
			chrome.DefaultStyles.Faint.Render("tab raises to "+compactTokens(r.model.MaxContext))
		if r.model.Raised {
			state = chrome.BrandInk(1).Bold(true).Render("raised") + chrome.DefaultStyles.Decor.Render(" · ") +
				chrome.DefaultStyles.Faint.Render("tab restores "+compactTokens(r.model.Context))
		}
		facts = append(facts, [2]string{"cap", state})
	}
	if m.compactable(r) {
		facts = append(facts, [2]string{"compact", m.compactFact(r)})
	}
	if r.model.Output > 0 {
		facts = append(facts, [2]string{"output", compactTokens(r.model.Output) + " tokens"})
	}
	if len(r.model.Input) > 0 {
		facts = append(facts, [2]string{"input", strings.Join(r.model.Input, ", ")})
	}
	return facts
}

// compactFact is where a row's model compacts: the window field while it is
// open, else the saved window.
func (m *ModelPickerModel) compactFact(r modelRow) string {
	faint, dot := chrome.DefaultStyles.Faint, chrome.DefaultStyles.Decor.Render(" · ")
	switch {
	case m.editing:
		return m.edit.View()
	case r.model.CompactAt == 0 && r.model.Context == 0:
		return faint.Render("unset")
	case r.model.CompactAt == 0:
		return faint.Render("model window")
	}
	return "at " + compactTokens(r.model.CompactAt) + dot + faint.Render("all sessions")
}

// compactTokensOrEmpty seeds the window field: nothing for no window.
func compactTokensOrEmpty(n int) string {
	if n == 0 {
		return ""
	}
	if n%1000 == 0 {
		return fmt.Sprintf("%dk", n/1000)
	}
	return strconv.Itoa(n)
}

// newWindowField is the details pane's window input.
func newWindowField() textinput.Model {
	input := chrome.NewField()
	input.Prompt = ""
	input.Placeholder = "100k"
	input.SetWidth(10)
	st := input.Styles()
	st.Focused.Placeholder = chrome.DefaultStyles.Faint
	input.SetStyles(st)
	input.Focus()
	return input
}

// compactTokens writes a token count as 8k, 400k or 1.05m.
func compactTokens(n int) string {
	switch {
	case n >= 1_000_000:
		return strings.TrimSuffix(strings.TrimRight(fmt.Sprintf("%.2f", float64(n)/1e6), "0"), ".") + "m"
	case n >= 1000:
		return fmt.Sprintf("%dk", n/1000)
	}
	return strconv.Itoa(n)
}

// summary is the highlighted row's facts on one line, for narrow screens.
func (m *ModelPickerModel) summary(r modelRow) string {
	if m.editing {
		return "compact  " + m.edit.View()
	}
	if r.typed {
		return chrome.DefaultStyles.Faint.Render("sent to " + r.profile + " as typed")
	}
	var parts []string
	if r.model.Context > 0 {
		parts = append(parts, compactTokens(m.window(r))+" context")
	}
	if raisable(r.model) && r.model.Raised {
		parts = append(parts, "cap raised")
	}
	if r.model.CompactAt > 0 {
		parts = append(parts, "compacts at "+compactTokens(r.model.CompactAt))
	}
	if r.model.Output > 0 {
		parts = append(parts, compactTokens(r.model.Output)+" output")
	}
	if len(r.model.Input) > 0 {
		parts = append(parts, strings.Join(r.model.Input, ", "))
	}
	if effort := m.effort(r); effort != "" {
		parts = append(parts, m.effortDescription(r))
	}
	return chrome.DefaultStyles.Faint.Render(strings.Join(parts, " · "))
}

// details renders the highlighted row's pane at exactly width × height.
func (m *ModelPickerModel) details(width, height int) []string {
	inner := max(1, width-2)
	r, ok := m.highlighted()
	if !ok {
		return paneBox([]string{"", chrome.DefaultStyles.Muted.Render("nothing matches"), chrome.DefaultStyles.Faint.Render("Type a model ID to use it as entered")}, inner, width, height)
	}
	var lines []string
	for _, l := range svWrap(r.displayName(), inner, 2) {
		lines = append(lines, chrome.DefaultStyles.Bold.Render(l))
	}
	meta := []string{chrome.DefaultStyles.Muted.Render(r.profile)}
	if protocol := m.catalog(r.profile).settings.Protocol; protocol != "" {
		meta = append(meta, chrome.DefaultStyles.Faint.Render(protocol))
	}
	if tag := m.tag(r); tag != "" {
		style := chrome.DefaultStyles.Faint
		if tag == "current" {
			style = chrome.DefaultStyles.Success
		}
		meta = append(meta, style.Render(tag))
	}
	lines = append(lines, strings.Join(meta, chrome.DefaultStyles.Decor.Render(" · ")), chrome.DefaultStyles.Decor.Render(strings.Repeat("─", inner)))

	note := func(text string) {
		for _, l := range svWrap(text, inner, 3) {
			lines = append(lines, chrome.DefaultStyles.Faint.Render(l))
		}
	}
	if r.typed {
		note(r.profile + " does not list this id; it is sent as typed, with your reasoning choice.")
	} else {
		if r.model.CyberStatus == "unknown" {
			note("Daybreak Blue could not be verified. " + r.model.CyberDetail)
		}
		facts := m.facts(r)
		{
			levels := m.effortLevelsFor(r)
			chosen := m.effort(r)
			marks := make([]string, len(levels))
			for i, level := range levels {
				label := reasoningName(level)
				if level == "inherit" {
					label = "Provider default"
				} else if supportedDefault := level == m.defaultLevel(r) && r.model.DefaultEffortSource == "albedo" &&
					(chosen == "default" || !profileEffort(m.rowProfileEffort(r))); !slices.Contains(r.model.Efforts, level) && !supportedDefault {
					label += " (unsupported)"
				} else if level == m.defaultLevel(r) {
					label += " (default)"
				}
				marks[i] = chrome.DefaultStyles.Faint.Render(label)
				selected := reasoningEffort(chosen, r.model.DefaultEffort, m.rowProfileEffort(r))
				if level == selected || level == "inherit" && selected == "" {
					marks[i] = chrome.BrandInk(1).Bold(true).Render(label)
				}
			}
			reasoning := [][2]string{{"reasoning", m.effortDescription(r)}, {"source", m.effortSource(r)}, {"levels", strings.Join(marks, chrome.DefaultStyles.Decor.Render(" · "))}}
			if profileEffort(m.rowProfileEffort(r)) {
				action := "ctrl+t use model default"
				if chosen == "default" {
					action = "ctrl+t use profile (" + reasoningName(m.rowProfileEffort(r)) + ")"
				}
				reasoning = append(reasoning, [2]string{"defaults", action})
			}
			facts = append(reasoning, facts...)
		}
		for _, f := range facts {
			lines = append(lines, factRows(f[0], f[1], inner)...)
		}
		if len(facts) == 0 {
			note("No other details for this model.")
		}
	}
	lines = append(lines, "")
	note("Enter changes only this session. Ctrl+S applies and saves defaults for this profile.")
	return paneBox(lines, inner, width, height)
}

func (m *ModelPickerModel) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}}
	if !m.Saving {
		hints = append(hints, chrome.Hint{Key: "enter", Does: "use model"})
	}
	hints = append(hints, chrome.Hint{Key: chrome.HorizontalKeys, Does: "reasoning"}, chrome.Hint{Key: "ctrl+s", Does: "save default"})
	if r, ok := m.highlighted(); ok && m.effort(r) != "inherit" {
		hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: "inherit"})
	}
	if r, ok := m.highlighted(); ok && profileEffort(m.rowProfileEffort(r)) {
		target := "model default"
		if m.effort(r) == "default" {
			target = "profile default"
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+t", Does: target})
	}
	if r, ok := m.highlighted(); ok && raisable(r.model) {
		label := "raise limit"
		if r.model.Raised {
			label = "lower limit"
		}
		hints = append(hints, chrome.Hint{Key: "tab", Does: label})
	}
	if r, ok := m.highlighted(); ok && m.compactable(r) {
		hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit"})
	}
	hints = append(hints, chrome.Hint{Key: "esc", Does: "back"})
	if m.editing {
		hints = []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "esc", Does: "cancel"}}
	}
	loading, models := 0, 0
	for _, c := range m.catalogs {
		if c.loading {
			loading++
		}
		models += len(c.models)
	}
	var right string
	switch {
	case m.Saving:
		right = chrome.DefaultStyles.Busy.Render("switching…")
	case m.saving != nil:
		right = chrome.DefaultStyles.Busy.Render("saving…")
	case m.Error != "":
		right = chrome.DefaultStyles.Error.Render(m.Error)
	case loading > 0:
		right = chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%d of %d profiles listed…", len(m.catalogs)-loading, len(m.catalogs)))
	default:
		right = chrome.DefaultStyles.Faint.Render(counted(models, "model")) + chrome.DefaultStyles.Decor.Render(" · ") +
			chrome.DefaultStyles.Faint.Render(counted(len(m.catalogs), "profile"))
	}
	return render(width, hints, right, m.Saving || m.saving != nil || m.Error != "")
}

func counted(n int, noun string) string {
	if n == 1 {
		return "1 " + noun
	}
	return fmt.Sprintf("%d %ss", n, noun)
}

func (m *ModelPickerModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
