package stats

import (
	"math"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// cardWidth is the widest a card's column grows.
const cardWidth = 60

// countUpFrames is how long a card's figure takes to count up.
const countUpFrames = 20

// rise is the frame the nth block under a card's figure appears on, so they
// come in one after another.
func rise(n int) int { return 3 + 4*n }

// block is part of a card: lines, and how long it stays when the terminal is
// too short for all of them; the lowest keep goes first.
type block struct {
	lines []string
	// small stands in for lines when the card needs the room.
	small []string
	keep  int
}

func gap(keep int) block { return block{lines: []string{""}, keep: keep} }

// spacing is the keep of the gaps between a card's parts, which go before
// anything that says something.
const spacing = 2

// fit drops what a column height tall cannot hold: the gaps first, then the
// big figure shrinks to one line, then blocks go lowest keep first, the later
// of a tie first.
func fit(blocks []block, height int) []string {
	total := func() int {
		n := 0
		for _, b := range blocks {
			n += len(b.lines)
		}
		return n
	}
	lowest := func() int {
		drop := -1
		for i, b := range blocks {
			if drop < 0 || b.keep <= blocks[drop].keep {
				drop = i
			}
		}
		return drop
	}
	for total() > height && len(blocks) > 0 {
		drop := lowest()
		if blocks[drop].keep > spacing {
			if i := slices.IndexFunc(blocks, func(b block) bool { return b.small != nil }); i >= 0 {
				blocks[i].lines, blocks[i].small = blocks[i].small, nil
				continue
			}
		}
		blocks = slices.Delete(blocks, drop, drop+1)
	}
	var out []string
	for _, b := range blocks {
		out = append(out, b.lines...)
	}
	return out[:min(len(out), height)]
}

// shown is lines once frame reaches from, and as many blank lines before, so
// a block taking its place never moves the ones around it.
func shown(lines []string, frame, from int) []string {
	if frame >= from {
		return lines
	}
	return make([]string, len(lines))
}

// wrap is a paragraph in lines width cells wide.
func wrap(text string, width int) []string {
	return strings.Split(ansi.Wrap(text, width, ""), "\n")
}

// faceAt is the card's kaomoji frame frames in, swaying a cell either way.
func faceAt(faces []string, frame int) string {
	face := faces[(frame/16)%len(faces)]
	sway := []string{"", " ", "  ", " "}[(frame/10)%4]
	return sway + chrome.BrandInk(0.85).Render(face)
}

// blocks are a card's parts at frame, width cells wide.
func (c card) blocks(width, frame int) []block {
	text := c.figure.at(float64(frame) / countUpFrames)
	small := wrap(chrome.GradientText(text, true), width)
	figure := block{lines: small, keep: 10}
	if big, ok := bigText(text); ok && ansi.StringWidth(big[0]) <= width {
		figure = block{lines: big, small: small, keep: 10}
	}
	kicker := chrome.BrandInk(0).Render("✦ ") + chrome.DefaultStyles.Muted.Render(c.kicker)
	out := []block{{lines: []string{kicker}, keep: 9}, gap(1), figure}
	if c.unit != "" {
		out = append(out, block{lines: shown([]string{chrome.DefaultStyles.Muted.Render(c.unit)}, frame, rise(0)), keep: 8})
	}
	for i, line := range c.lines {
		out = append(out, gap(spacing), block{lines: shown(wrap(line, width), frame, rise(1+i)), keep: 7 - i})
	}
	if c.visual != nil {
		out = append(out, gap(spacing), block{lines: shown(c.visual(width, frame), frame, rise(1+len(c.lines))), keep: 3})
	}
	return append(out, gap(spacing), block{lines: shown([]string{faceAt(c.faces, frame)}, frame, rise(2+len(c.lines))), keep: 6})
}

// pause is the card shown while there is no story: counting, or failed.
func (p *Player) pause() card {
	if p.Error != "" {
		return card{
			kicker: "albedo wrapped", figure: words("that didn't work"),
			lines: []string{chrome.DefaultStyles.Faint.Render(p.Error), "press " + em("r") + " to try again."},
			faces: []string{"(・_・;)"},
		}
	}
	year := strconv.Itoa(p.year)
	figure := words("gathering your " + year + strings.Repeat(".", (p.clock/6)%4))
	var skip []string
	if p.greeting {
		skip = []string{chrome.DefaultStyles.Faint.Render("esc to skip. i'll tell you when it's ready ♡")}
	}
	progress := p.progressNow()
	if progress == nil {
		return card{
			kicker: "albedo wrapped " + year, figure: figure,
			lines: append([]string{"i'm reading back through everything we did this year, kaomoji and all. this takes a moment."}, skip...),
			faces: []string{"(˘ω˘)"},
		}
	}
	faces := []string{"(˘ω˘)"}
	if progress.Phase == daemon.ProgressCounting {
		faces = []string{"φ(・ω・ )", "φ(・ω・ )ﾉ"}
	}
	return card{
		kicker: "albedo wrapped " + year, figure: figure,
		lines: []string{progressWords(*progress, year)},
		visual: func(width, _ int) []string {
			bar := []string{progressBar(*progress, min(width, 40))}
			if skip != nil {
				bar = append(append(bar, ""), wrap(skip[0], width)...)
			}
			return bar
		},
		faces: faces,
	}
}

// progressNow is how far the daemon has got with a year it still counts, or
// nil when it has not said.
func (p *Player) progressNow() *daemon.WrappedProgress {
	if p.state == nil || p.state.Status != daemon.WrappedComputing {
		return nil
	}
	return p.state.Progress
}

// progressWords is what the daemon is doing, in words.
func progressWords(progress daemon.WrappedProgress, year string) string {
	if progress.Phase == daemon.ProgressCounting {
		return "counting kaomoji in " + year + "'s messages"
	}
	return "reading older history for the hourly counts"
}

// progressShare is how far through its phase the daemon is, 0 to 100.
func progressShare(progress daemon.WrappedProgress) int {
	if progress.Total <= 0 {
		return 0
	}
	return int(min(100, max(0, progress.Done*100/progress.Total)))
}

// progressBar is a bar width cells wide, the share done in the brand ramp,
// with the share after it.
func progressBar(progress daemon.WrappedProgress, width int) string {
	share := progressShare(progress)
	label := " " + strconv.Itoa(share) + "%"
	room := max(1, width-len(label))
	filled := room * share / 100
	return chrome.GradientText(strings.Repeat("━", filled), true) +
		chrome.DefaultStyles.Decor.Render(strings.Repeat("─", room-filled)) +
		chrome.DefaultStyles.Faint.Render(label)
}

// ViewWithFooter draws the card on screen under the progress line, with
// confetti falling around it on the finale.
func (p *Player) ViewWithFooter(render chrome.FooterRenderer) string {
	width, height := max(1, p.Width), max(1, p.Height)
	top := []string{p.progress(width)}
	bottom := []string{p.footer(render, width)}
	if height >= 12 {
		top, bottom = append(top, ""), append([]string{""}, bottom...)
	}
	rows := max(0, height-len(top)-len(bottom))
	// The waiting and failed cards show whole from the start; their clock only
	// moves the dots and the kaomoji.
	c, frame := p.pause(), p.clock+rise(4)
	if p.playing() {
		c, frame = p.cards[p.at], p.frame
	}
	column := min(cardWidth, max(1, width-4))
	if width < 24 {
		column = width
	}
	left := (width - column) / 2
	content := fit(c.blocks(column, frame), rows)
	first := max(0, (rows-len(content))/2)
	var fall confetti
	if c.confetti {
		fall = confettiAt(frame, width, rows)
	}
	lines := top
	for y := range rows {
		line := ""
		if i := y - first; i >= 0 && i < len(content) {
			line = content[i]
		}
		if line == "" {
			lines = append(lines, fall.cells(y, 0, width))
			continue
		}
		lines = append(lines, fall.cells(y, 0, left)+chrome.Fit(line, column)+fall.cells(y, left+column, width))
	}
	return strings.Join(append(lines, bottom...), "\n")
}

// progress is a segment for each card: those played filled, the one on screen
// filling as it plays, the rest to come. A terminal too narrow for them says
// how far along it is instead.
func (p *Player) progress(width int) string {
	n := len(p.cards)
	if n == 0 {
		return ""
	}
	if width < 2*n {
		return chrome.DefaultStyles.Faint.Render(strconv.Itoa(p.at+1) + "/" + strconv.Itoa(n))
	}
	room := width - (n - 1)
	segments := make([]string, n)
	for i := range n {
		w := room / n
		if i < room%n {
			w++
		}
		filled := 0
		switch {
		case i < p.at:
			filled = w
		case i == p.at:
			filled = int(math.Round(float64(w) * p.played()))
		}
		ink := chrome.BrandInk(float64(i) / float64(max(1, n-1)))
		segments[i] = ink.Render(strings.Repeat("━", filled)) + chrome.DefaultStyles.Decor.Render(strings.Repeat("─", w-filled))
	}
	return strings.Join(segments, " ")
}

// played is how much of the card on screen has played: all of the last.
func (p *Player) played() float64 {
	if p.at == len(p.cards)-1 {
		return 1
	}
	return min(1, float64(p.frame)/float64(p.cards[p.at].frames()))
}

func (p *Player) Keys(width int, render chrome.FooterRenderer) string {
	return p.footer(render, width)
}

func (p *Player) footer(render chrome.FooterRenderer, width int) string {
	closeHint := chrome.Hint{Key: "esc", Does: "close"}
	switch {
	case p.Error != "" && !p.playing():
		return render(width, []chrome.Hint{{Key: "r", Does: "retry"}, closeHint}, "", false)
	case !p.playing():
		if p.greeting {
			closeHint.Does = "skip"
		}
		status := "counting…"
		if progress := p.progressNow(); progress != nil {
			status = progress.Phase + " · " + strconv.Itoa(progressShare(*progress)) + "%"
		}
		return render(width, []chrome.Hint{closeHint}, chrome.DefaultStyles.Faint.Render(status), false)
	}
	var hints []chrome.Hint
	switch p.at {
	case len(p.cards) - 1:
		hints = []chrome.Hint{{Key: "enter", Does: "open /stats"}, {Key: "c", Does: "copy summary"}, {Key: "left", Does: "back"}, {Key: "r", Does: "replay"}, closeHint}
	case len(p.cards) - 2:
		hints = []chrome.Hint{{Key: "right", Does: "one more"}, {Key: "s", Does: "open /stats"}, {Key: "c", Does: "copy summary"}, {Key: "r", Does: "replay"}, closeHint}
	default:
		pause := "pause"
		if p.paused {
			pause = "play"
		}
		hints = []chrome.Hint{{Key: "right", Does: "next"}, {Key: "left", Does: "back"}, {Key: "p", Does: pause}, closeHint}
	}
	status := strconv.Itoa(p.at+1) + " of " + strconv.Itoa(len(p.cards))
	switch {
	case p.clock < p.copiedUntil:
		status = "copied ♡"
	case p.paused:
		status += " · paused"
	}
	return render(width, hints, chrome.DefaultStyles.Faint.Render(status), false)
}

// glyphs is the figure font: three rows a character, drawn in half blocks.
var glyphs = map[rune][3]string{
	'0': {"█▀█", "█ █", "▀▀▀"},
	'1': {"▀█ ", " █ ", "▀▀▀"},
	'2': {"▀▀█", "█▀▀", "▀▀▀"},
	'3': {"▀▀█", " ▀█", "▀▀▀"},
	'4': {"█ █", "▀▀█", "  ▀"},
	'5': {"█▀▀", "▀▀█", "▀▀▀"},
	'6': {"█▀▀", "█▀█", "▀▀▀"},
	'7': {"▀▀█", "  █", "  ▀"},
	'8': {"█▀█", "█▀█", "▀▀▀"},
	'9': {"█▀█", "▀▀█", "▀▀▀"},
	',': {" ", " ", "▜"},
	'.': {" ", " ", "▀"},
	'%': {"▀ ▄", "▄▀ ", "  ▀"},
}

// bigText is text in the figure font along the brand ramp, and false when it
// has a character the font does not draw.
func bigText(text string) ([]string, bool) {
	runes := []rune(text)
	if len(runes) == 0 {
		return nil, false
	}
	rows := make([][]string, 3)
	for i, r := range runes {
		glyph, ok := glyphs[r]
		if !ok {
			return nil, false
		}
		ink := chrome.BrandInk(float64(i) / float64(max(1, len(runes)-1)))
		for row := range rows {
			rows[row] = append(rows[row], ink.Render(glyph[row]))
		}
	}
	return []string{strings.Join(rows[0], " "), strings.Join(rows[1], " "), strings.Join(rows[2], " ")}, true
}

// familyTree draws agents spawning agents, a level more every few frames, as
// deep as they went and no deeper than three.
func familyTree(depth, frame int) []string {
	levels := min(depth, 3) + 1
	leaves := 1 << (levels - 1)
	const spacing = 4
	width := (leaves-1)*spacing + 1
	at := func(level, node int) int {
		span := leaves >> level
		return (node*span*spacing + (node*span+span-1)*spacing) / 2
	}
	marks := []string{"✦", "✧", "⋆", "·"}
	var out []string
	for level := range levels {
		if frame < rise(level) {
			break
		}
		ink := chrome.BrandInk(float64(level) / 3)
		if level > 0 {
			line := []rune(strings.Repeat(" ", width))
			for parent := range 1 << (level - 1) {
				l, r, mid := at(level, 2*parent), at(level, 2*parent+1), at(level-1, parent)
				for x := l; x <= r; x++ {
					line[x] = '─'
				}
				line[l], line[r], line[mid] = '┌', '┐', '┴'
			}
			out = append(out, chrome.DefaultStyles.Decor.Render(string(line)))
		}
		line := []rune(strings.Repeat(" ", width))
		for node := range 1 << level {
			line[at(level, node)] = []rune(marks[level])[0]
		}
		out = append(out, ink.Render(string(line)))
	}
	return out
}

// daysLine is the turns of each day as rising bars two rows tall, the latest
// that fit, growing in from the left, with the busiest day marked under them.
func daysLine(r daemon.StatsReport, width, frame int) []string {
	if len(r.Days) == 0 {
		return nil
	}
	turnsOn := map[string]int64{}
	for _, d := range r.Days {
		turnsOn[d.Date] = d.Turns
	}
	first, _ := time.Parse(daemon.StatsDateLayout, r.Days[0].Date)
	last, _ := time.Parse(daemon.StatsDateLayout, r.Days[len(r.Days)-1].Date)
	days := min(width, int(last.Sub(first).Hours()/24)+1)
	start := last.AddDate(0, 0, 1-days)
	grown := days * max(0, frame-rise(2)) / countUpFrames
	values := make([]int64, days)
	marker := -1
	for i := range days {
		date := start.AddDate(0, 0, i).Format(daemon.StatsDateLayout)
		if r.BusiestDay != nil && date == r.BusiestDay.Date {
			marker = i
		}
		if i < grown {
			values[i] = turnsOn[date]
		}
	}
	out := columns(values, 2, 1, 1)
	if marker >= 0 && marker < grown {
		label := "▲ " + dayName(r.BusiestDay.Date)
		at := marker
		if at+ansi.StringWidth(label) > width {
			label = dayName(r.BusiestDay.Date) + " ▲"
			at = max(0, marker-ansi.StringWidth(label)+1)
		}
		out = append(out, strings.Repeat(" ", at)+chrome.DefaultStyles.Faint.Render(label))
	}
	return out
}

// confetti is where the pieces falling this frame are: a glyph by row and
// column.
type confetti map[[2]int]string

// confettiPieces is how many pieces fall, and confettiFrames for how long.
const (
	confettiPieces = 48
	confettiFrames = 90
)

var confettiGlyphs = []string{"✧", "✦", "✿", "⋆", "❀", "*", "+", "·"}

// confettiAt is the confetti frame frames after the card opened, over a body
// width by rows. Each piece's start, speed and color come from its index, so
// a frame draws the same every time.
func confettiAt(frame, width, rows int) confetti {
	fall := confetti{}
	if frame >= confettiFrames || rows == 0 {
		return fall
	}
	for i := range confettiPieces {
		h := (i + 1) * 2654435761 % (1 << 32)
		x := h%width + (frame/8+i)%3 - 1
		y := frame*(1+(h>>16)%3)/4 - (h>>8)%rows
		if x < 0 || x >= width || y < 0 || y >= rows {
			continue
		}
		ink := chrome.BrandInk(float64((h>>12)%100) / 100)
		fall[[2]int{y, x}] = ink.Render(confettiGlyphs[(h>>4)%len(confettiGlyphs)])
	}
	return fall
}

// cells is row y from column from up to to: spaces, with any confetti there.
func (c confetti) cells(y, from, to int) string {
	if len(c) == 0 {
		return strings.Repeat(" ", max(0, to-from))
	}
	var b strings.Builder
	for x := from; x < to; x++ {
		if glyph, ok := c[[2]int{y, x}]; ok {
			b.WriteString(glyph)
		} else {
			b.WriteByte(' ')
		}
	}
	return b.String()
}
