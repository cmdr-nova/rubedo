package stats

import (
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"

	"github.com/charmbracelet/x/ansi"
)

// twoColumns is the narrowest page that sets sections side by side.
const twoColumns = 104

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/stats")
	return terminalui.Page{
		Title:  title,
		Meta:   chrome.DefaultStyles.Faint.Render(m.meta()),
		List:   m.body,
		Footer: m.footer(render, max(1, m.Width)),
	}
}

// meta is the header's right end: the scope, and since when.
func (m *Model) meta() string {
	scope := strconv.Itoa(m.year)
	if m.year == allTime {
		scope = "all time"
	}
	report, ok := m.report()
	if !ok {
		return scope
	}
	met, ok := metOn(report)
	switch {
	case !ok:
		return scope
	case m.year == allTime:
		return scope + " · since " + strings.ToLower(met.Format("2 January 2006"))
	case met.Year() == m.year:
		return scope + " · since " + strings.ToLower(met.Format("2 January"))
	}
	return scope
}

// body is the dashboard from the scroll position, which it keeps inside what
// there is to show.
func (m *Model) body(width, height int) []string {
	lines := m.lines(width)
	*m.scroll = min(*m.scroll, max(0, len(lines)-height))
	return widgets.DrawFrom(len(lines), func(i int) string { return lines[i] }, *m.scroll, width, height)
}

func (m *Model) lines(width int) []string {
	report, ok := m.report()
	note := func(text string) []string {
		return []string{"", " " + chrome.DefaultStyles.Faint.Render(text)}
	}
	switch {
	case !ok && m.Loading:
		return note("counting… (˘ω˘)")
	case !ok && m.Error != "":
		return note("couldn't read the stats from the daemon")
	case !ok:
		return nil
	}
	if report.Progress == nil && report.Totals.ActiveDays == 0 {
		return note("nothing to count here yet. talk to me a little and come back (•ᴗ•)")
	}
	if report.Progress == nil {
		return dashboard(report, width-1)
	}
	// Totals the daemon is still gathering say so above them.
	gathering := note("still gathering older history · " + strconv.Itoa(progressShare(*report.Progress)) + "%")
	if report.Totals.ActiveDays == 0 {
		return gathering
	}
	return append(gathering[1:], append([]string{""}, dashboard(report, width-1)...)...)
}

// dashboard is every section of a report, one column on a narrow page and two
// side by side on a wide one, inset by a cell.
func dashboard(r daemon.StatsReport, width int) []string {
	var out []string
	add := func(lines ...string) {
		if len(out) > 0 {
			out = append(out, "")
		}
		out = append(out, lines...)
	}
	pair := func(left, right func(int) []string) {
		if width < twoColumns {
			add(left(width)...)
			add(right(width)...)
			return
		}
		lw := (width - 3) / 2
		add(beside(left(lw), right(width-lw-3), lw, 3)...)
	}
	add(tiles(r, width)...)
	add(calendarSection(r, width)...)
	pair(func(w int) []string { return hoursSection(r, w) }, func(w int) []string { return weekSection(r, w) })
	pair(func(w int) []string { return modelsSection(r, w) }, func(w int) []string { return workspacesSection(r, w) })
	pair(func(w int) []string { return toolsSection(r, w) }, func(w int) []string { return sessionsSection(r, w) })
	pair(func(w int) []string { return momentsSection(r, w) }, func(w int) []string { return factsSection(r, w) })
	signoff := "˚ ✦ . ˚ made with love by albedo ˚ . ✦ ˚"
	add(strings.Repeat(" ", max(0, (width-ansi.StringWidth(signoff))/2)) + chrome.DefaultStyles.Faint.Render(signoff))
	for i, line := range out {
		out[i] = " " + line
	}
	return out
}

// tile is one headline count: the number, then what it counts.
type tile struct{ value, label string }

const tileWidth = 20

func tiles(r daemon.StatsReport, width int) []string {
	t := r.Totals
	all := []tile{
		{grouped(t.Sessions), "sessions"},
		{grouped(t.TypedMessages), "messages you typed"},
		{grouped(t.TurnsCompleted), "turns answered"},
		{grouped(t.Cells), "python cells"},
		{short(t.OutputTokens), "tokens written"},
		{strconv.FormatFloat(percent(t.CachedInputTokens, t.InputTokens), 'f', 1, 64) + "%", "input from cache"},
		{grouped(t.Subagents), "subagents"},
		{counted(t.LongestStreakDays, "day"), "longest streak"},
		{grouped(t.ActiveDays), "active days"},
		{strconv.FormatFloat(float64(t.ThoughtMs)/float64(time.Hour/time.Millisecond), 'f', 0, 64) + " h", "spent thinking"},
		{grouped(t.TurnsInterrupted), "times you said stop"},
		{grouped(t.ProviderErrors), "provider errors"},
	}
	return tileGrid(all, width, max(1, (width+2)/(tileWidth+2)))
}

// tileGrid lays tiles out in rows of columns, two cells apart.
func tileGrid(all []tile, width, columns int) []string {
	w := (width - 2*(columns-1)) / columns
	var out []string
	for start := 0; start < len(all); start += columns {
		if start > 0 {
			out = append(out, "")
		}
		var values, labels []string
		for i, tl := range all[start:min(len(all), start+columns)] {
			values = append(values, chrome.Fit(chrome.BrandInk(float64(start+i)/float64(len(all)-1)).Bold(true).Render(tl.value), w))
			labels = append(labels, chrome.Fit(chrome.DefaultStyles.Faint.Render(tl.label), w))
		}
		out = append(out, strings.Join(values, "  "), strings.Join(labels, "  "))
	}
	return out
}

// zone is the clock the report counted on.
func zone(r daemon.StatsReport) *time.Location {
	return time.FixedZone("report", int(r.UtcOffsetMinutes)*60)
}

func calendarSection(r daemon.StatsReport, width int) []string {
	right := ""
	if r.BusiestDay != nil {
		right = "busiest: " + dayName(r.BusiestDay.Date) + " · " + grouped(r.BusiestDay.Turns)
	}
	return append([]string{heading("turns per day", right, width)}, calendar(r, width)...)
}

// calendar is the turns of each day as a shade, a column a week from Monday,
// the latest weeks that fit.
func calendar(r daemon.StatsReport, width int) []string {
	if len(r.Days) == 0 {
		return []string{chrome.DefaultStyles.Faint.Render("no days yet")}
	}
	const label = 4
	turnsOn := make(map[string]int64, len(r.Days))
	var most int64
	for _, d := range r.Days {
		turnsOn[d.Date] = d.Turns
		most = max(most, d.Turns)
	}
	first, end := calendarSpan(r)
	start := first.AddDate(0, 0, -((int(first.Weekday()) + 6) % 7))
	weeks := int(end.Sub(start).Hours()/24)/7 + 1
	// A week is two shades and a gap where it fits, which draws a day about
	// square, else one shade and a gap, else one shade.
	cw := min(3, max(1, (width-label)/weeks))
	shown := min(weeks, max(1, (width-label)/cw))
	start = start.AddDate(0, 0, 7*(weeks-shown))
	rows := make([][]string, 7)
	for week := range shown {
		for day := range rows {
			date := start.AddDate(0, 0, 7*week+day)
			glyph := " "
			if !date.After(end) && !date.Before(first) {
				glyph = heat(shades, level(turnsOn[date.Format(daemon.StatsDateLayout)], most))
			}
			if cw == 3 {
				glyph += glyph
			}
			rows[day] = append(rows[day], glyph+strings.Repeat(" ", min(1, cw-1)))
		}
	}
	out := []string{chrome.DefaultStyles.Faint.Render(strings.Repeat(" ", label) + monthLabels(start, shown, cw))}
	for day, cells := range rows {
		name := ""
		if day%2 == 0 {
			name = weekdays[day][:3]
		}
		out = append(out, chrome.DefaultStyles.Faint.Render(chrome.Fit(name, label))+strings.Join(cells, ""))
	}
	legend := []string{chrome.DefaultStyles.Faint.Render("less")}
	for lvl := range shades {
		legend = append(legend, heat(shades, lvl))
	}
	legend = append(legend, chrome.DefaultStyles.Faint.Render("more"))
	return append(out, strings.Repeat(" ", label)+strings.Join(legend, " "))
}

// calendarSpan is the first active day and the last day the calendar draws:
// the day the report was read, or the year's last day when that is earlier.
func calendarSpan(r daemon.StatsReport) (first, end time.Time) {
	first, _ = time.Parse(daemon.StatsDateLayout, r.Days[0].Date)
	generated, _ := time.Parse(time.RFC3339, r.GeneratedAt)
	read := generated.In(zone(r))
	end = time.Date(read.Year(), read.Month(), read.Day(), 0, 0, 0, 0, time.UTC)
	if r.Year != nil {
		if last := time.Date(int(*r.Year), 12, 31, 0, 0, 0, 0, time.UTC); end.After(last) {
			end = last
		}
	}
	return first, end
}

// monthLabels names each month over the week it begins in, when the name
// fits before the next.
func monthLabels(start time.Time, weeks, cw int) string {
	months := []byte(strings.Repeat(" ", weeks*cw+1))
	at := 0
	for week := range weeks {
		for day := range 7 {
			date := start.AddDate(0, 0, 7*week+day)
			if date.Day() != 1 || week*cw < at || week*cw+3 > len(months) {
				continue
			}
			copy(months[week*cw:], strings.ToLower(date.Format("Jan")))
			at = week*cw + 4
		}
	}
	return strings.TrimRight(string(months), " ")
}

func hoursSection(r daemon.StatsReport, width int) []string {
	peak := peakHour(r.Hours)
	out := []string{heading("when you write", chronotypeOf(r.Hours).name, width)}
	out = append(out, histogram(r.Hours, width, 4)...)
	out = append(out, chrome.DefaultStyles.Faint.Render("busiest at "+hourName(peak)+" · "+grouped(sum(r.Hours))+" messages"))
	if earned := badges(r); len(earned) > 0 {
		out = append(out, chrome.DefaultStyles.Faint.Render("also: ")+chrome.DefaultStyles.Muted.Render(badgeNames(earned)))
	}
	return out
}

func weekSection(r daemon.StatsReport, width int) []string {
	out := []string{heading("by weekday", "most on "+favouriteWeekday(r.Punchcard)+"s", width)}
	return append(out, punchcard(r.Punchcard, width)...)
}

func modelsSection(r daemon.StatsReport, width int) []string {
	rows := make([]row, 0, len(r.Models))
	for _, model := range r.Models {
		rows = append(rows, row{label: model.Model, value: model.Calls, note: strconv.FormatFloat(percent(model.Calls, r.Totals.ProviderCalls), 'f', 1, 64) + "%"})
	}
	return append([]string{heading("models", "calls", width)}, ranked(rows, width, 1)...)
}

func workspacesSection(r daemon.StatsReport, width int) []string {
	rows := make([]row, 0, len(r.Workspaces))
	for _, ws := range r.Workspaces {
		rows = append(rows, row{label: chrome.HomePath(ws.Path), value: ws.Sessions})
	}
	return append([]string{heading("workspaces", "sessions", width)}, ranked(rows, width, 1)...)
}

// toolsSection lists the tools beside python, which every turn runs through
// and would leave the others a sliver of bar.
func toolsSection(r daemon.StatsReport, width int) []string {
	rows := make([]row, 0, len(r.Tools))
	for _, tool := range r.Tools {
		if tool.Name != "python" {
			rows = append(rows, row{label: tool.Name, value: tool.Calls})
		}
	}
	out := append([]string{heading("tools beyond python", "calls", width)}, ranked(rows, width, 1)...)
	return append(out, chrome.DefaultStyles.Faint.Render("python itself ran "+grouped(r.Totals.Cells)+" cells"))
}

func sessionsSection(r daemon.StatsReport, width int) []string {
	rows := make([]row, 0, len(r.LongestSessions))
	for _, session := range r.LongestSessions {
		rows = append(rows, row{label: chrome.SessionTitle(session.Title), value: session.Rows})
	}
	return append([]string{heading("epic sessions", "rows", width)}, listed(rows, width)...)
}

// momentsSection is the year's highlights that are not a ranked list.
func momentsSection(r daemon.StatsReport, width int) []string {
	t := r.Totals
	var rows []row
	if s := r.LongestStreak; s != nil {
		rows = append(rows, row{label: "longest streak, from " + dayName(s.Start), value: t.LongestStreakDays, note: "days"})
	}
	if d := r.BusiestDay; d != nil {
		rows = append(rows, row{label: "turns on " + dayName(d.Date), value: d.Turns})
	}
	rows = append(rows,
		row{label: "subagents, from " + grouped(t.SubagentParents) + " parents", value: t.Subagents},
		row{label: "generations of agents", value: t.MaxAgentDepth},
		row{label: "turns that ended in an error", value: t.TurnsFailed},
		row{label: "provider requests", value: t.ProviderCalls},
	)
	return append([]string{heading("moments", "", width)}, listed(rows, width)...)
}

func factsSection(r daemon.StatsReport, width int) []string {
	rows := make([]row, 0, len(r.ExtensionFacts))
	for _, f := range r.ExtensionFacts {
		rows = append(rows, row{label: chrome.SingleLine(f.Label), value: f.Value})
	}
	return append([]string{heading("made & tended", "", width)}, listed(rows, width)...)
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	other := "all time"
	if m.year == allTime {
		other = strconv.Itoa(m.thisYear)
	}
	hints := []chrome.Hint{{Key: "tab", Does: other}, {Key: chrome.VerticalKeys, Does: "scroll"}, {Key: "ctrl+r", Does: "refresh"}, {Key: "esc", Does: "back"}}
	if m.Error != "" {
		hints = []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "tab", Does: other}, {Key: "esc", Does: "back"}}
	}
	status, urgent := chrome.DefaultStyles.Faint.Render("tokens by day are in /usage"), false
	switch {
	case m.Loading:
		status = chrome.DefaultStyles.Faint.Render("counting…")
	case m.Error != "":
		status, urgent = chrome.DefaultStyles.Error.Render(m.Error), true
	}
	return render(width, hints, status, urgent)
}
