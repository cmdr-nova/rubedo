package stats

import (
	"math"
	"strings"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// eighths are a cell filled from the left one eighth at a time.
var eighths = []string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"}

// risers are a cell filled from the bottom one eighth at a time.
var risers = []string{" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"}

// shades are a calendar day's levels: nothing, then four steps of more.
var shades = []string{"·", "░", "▒", "▓", "█"}

// dots are a punchcard hour's levels.
var dots = []string{" ", "·", "∙", "•", "●"}

// level is v's step of most in four: 0 for nothing, else 1 to 4.
func level(v, most int64) int {
	if v <= 0 || most <= 0 {
		return 0
	}
	return min(4, max(1, int(math.Ceil(4*float64(v)/float64(most)))))
}

// heat colors a level's glyph along the brand ramp, nothing in Decor.
func heat(glyphs []string, lvl int) string {
	if lvl == 0 {
		return chrome.DefaultStyles.Decor.Render(glyphs[0])
	}
	return chrome.BrandInk(float64(lvl-1) / 3).Render(glyphs[lvl])
}

// bar is value against most in at most width cells, to an eighth of a cell,
// grown to share of its length. Any value above nothing shows.
func bar(value, most int64, width int, share float64) string {
	if most <= 0 || width <= 0 || value <= 0 {
		return ""
	}
	n := int(math.Round(float64(value) / float64(most) * float64(width*8) * min(1, max(0, share))))
	if share >= 1 {
		n = max(1, n)
	}
	text := strings.Repeat("█", n/8) + eighths[n%8]
	return chrome.BrandInk(0.2).Render(text)
}

// heading heads a section: its name, a rule, and what it adds on the right.
func heading(name, right string, width int) string {
	left := chrome.DefaultStyles.Muted.Render(name)
	if right != "" {
		right = chrome.DefaultStyles.Faint.Render(right)
	}
	rule := width - ansi.StringWidth(left) - ansi.StringWidth(right) - 2
	if right == "" {
		rule++
	}
	if rule < 1 {
		return ansi.Truncate(left+" "+right, width, "…")
	}
	line := left + " " + chrome.DefaultStyles.Decor.Render(strings.Repeat("─", rule))
	if right != "" {
		line += " " + right
	}
	return line
}

// beside lays two columns side by side, the left one width lw, gap apart.
func beside(left, right []string, lw, gap int) []string {
	rows := max(len(left), len(right))
	out := make([]string, rows)
	for i := range rows {
		var l, r string
		if i < len(left) {
			l = left[i]
		}
		if i < len(right) {
			r = right[i]
		}
		out[i] = chrome.Fit(l, lw) + strings.Repeat(" ", gap) + r
	}
	return out
}

// row is one entry of a ranked list: what it is, how many, and a note after.
type row struct {
	label, note string
	value       int64
}

// ranked is a list with each entry's count right-aligned and, when there is
// room, a bar of it against the first's. grow is how far the bars have grown.
func ranked(rows []row, width int, grow float64) []string { return rankedList(rows, width, grow, true) }

// listed is a list with each entry's count right-aligned.
func listed(rows []row, width int) []string { return rankedList(rows, width, 0, false) }

func rankedList(rows []row, width int, grow float64, bars bool) []string {
	if len(rows) == 0 {
		return []string{chrome.DefaultStyles.Faint.Render("nothing yet")}
	}
	var most int64
	labelW, valueW, noteW := 0, 0, 0
	for _, r := range rows {
		most = max(most, r.value)
		labelW = max(labelW, ansi.StringWidth(r.label))
		valueW = max(valueW, len(grouped(r.value)))
		noteW = max(noteW, ansi.StringWidth(r.note))
	}
	if noteW > 0 {
		noteW++
	}
	barW := 0
	if bars {
		labelW = min(labelW, max(8, (width-valueW-noteW)*11/20))
		barW = width - labelW - valueW - noteW - 2
	}
	if barW < 4 {
		barW, labelW = 0, max(1, width-valueW-noteW-1)
	}
	out := make([]string, 0, len(rows))
	for _, r := range rows {
		line := chrome.Fit(r.label, labelW) + " "
		if barW > 0 {
			line += chrome.Fit(bar(r.value, most, barW, grow), barW) + " "
		}
		line += chrome.DefaultStyles.Muted.Render(chrome.Cell(grouped(r.value), valueW, true))
		if noteW > 0 {
			line += chrome.DefaultStyles.Faint.Render(chrome.Cell(r.note, noteW, true))
		}
		out = append(out, line)
	}
	return out
}

// hourAxis labels hours across columns cw cells wide: 12am, 6am, 12pm, 6pm.
func hourAxis(indent, cw int) string {
	var b strings.Builder
	b.WriteString(strings.Repeat(" ", indent))
	at := 0
	for _, hour := range []int{0, 6, 12, 18} {
		col := hour * cw
		label := hourName(hour)
		if col < at {
			continue
		}
		b.WriteString(strings.Repeat(" ", col-at))
		b.WriteString(label)
		at = col + len(label)
	}
	return chrome.DefaultStyles.Faint.Render(b.String())
}

// hourColumn is how many cells each of 24 hours gets in width: one to three.
func hourColumn(width int) int { return min(3, max(1, width/24)) }

// histogram is 24 hours as bars rows tall, labelled underneath.
func histogram(hours []int64, width, rows int) []string {
	cw := hourColumn(width)
	return append(columns(hours, rows, cw, 1), hourAxis(0, cw))
}

// columns are values as bars rows tall, cw cells apart, each eighth of a cell
// a step, grown to share of their height and colored along the brand ramp.
func columns(values []int64, rows, cw int, share float64) []string {
	most := int64(0)
	for _, v := range values {
		most = max(most, v)
	}
	out := make([]string, rows)
	for r := range rows {
		var b strings.Builder
		for i, v := range values {
			filled := 0
			if most > 0 && v > 0 {
				filled = max(1, int(math.Round(float64(v)/float64(most)*float64(rows*8)*min(1, share))))
			}
			fill := min(8, max(0, filled-(rows-1-r)*8))
			b.WriteString(chrome.BrandInk(float64(i) / float64(max(1, len(values)-1))).Render(risers[fill]))
			b.WriteString(strings.Repeat(" ", cw-1))
		}
		out[r] = b.String()
	}
	return out
}

// punchcard is typed messages by weekday and hour as dots, Monday first.
func punchcard(card [][]int64, width int) []string {
	const label = 4
	cw := hourColumn(width - label)
	most := int64(0)
	for _, day := range card {
		for _, v := range day {
			most = max(most, v)
		}
	}
	out := make([]string, 0, len(card)+1)
	for day, hours := range card {
		var b strings.Builder
		b.WriteString(chrome.DefaultStyles.Faint.Render(chrome.Fit(weekdays[day][:3], label)))
		for _, v := range hours {
			b.WriteString(heat(dots, level(v, most)))
			b.WriteString(strings.Repeat(" ", cw-1))
		}
		out = append(out, b.String())
	}
	return append(out, hourAxis(label, cw))
}
