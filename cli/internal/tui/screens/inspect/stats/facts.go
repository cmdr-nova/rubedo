// Package stats implements the /stats dashboard and the /wrapped player: the
// same facts the daemon keeps, once as a page and once as a yearly story.
package stats

import (
	"fmt"
	"math"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
)

// archetype is a name the year earns, the line that goes with it and its
// kaomoji: a chronotype from the hours someone writes in, or a badge.
type archetype struct {
	name, line, face string
}

// The chronotypes, in the order chronotypeOf tests for them.
var (
	lighthouse  = archetype{"the lighthouse", "always on, any hour, any tide", "✧(˶ᵔ ᵕ ᵔ˶)✧"}
	philosopher = archetype{"the 3am philosopher", "the big questions only come out after 1am", "(｡-ω-)zzz?"}
	nightOwl    = archetype{"the night owl", "your best ideas show up after midnight", "(っ˘ω˘ς )"}
	earlyBird   = archetype{"the early bird", "coffee in one hand, prompt in the other", "( ˘▽˘)っ旦"}
	sunbeam     = archetype{"the sunbeam", "a daytime builder through and through", "☼(•‿•)"}
)

// The badges a year can earn besides its chronotype.
var (
	weekendWarrior = archetype{"the weekend warrior", "saturdays are for shipping", "ᕦ(ò_óˇ)ᕤ"}
	sprinter       = archetype{"the sprinter", "huge bursts, then a breather", "ε=ε=ε=┌(;・_・)┘"}
	steadyStream   = archetype{"the steady stream", "a little every day, the way rivers carve canyons", "(˘･_･˘)~♪"}
	conductor      = archetype{"the conductor", "an orchestra of subagents, and you holding the baton", "♪～(￣、￣ )ノ"}
)

// chronotypeOf reads typed messages by hour, first match winning: a
// lighthouse has no hour under 60% of the mean, a 3am philosopher peaks at
// 1, 2 or 3am, a night owl writes more than a quarter of it before 6am, an
// early bird peaks before 11am, and everyone else is a sunbeam. Shares are
// compared in whole numbers, so a boundary lands the same way in every client.
func chronotypeOf(hours []int64) archetype {
	total := sum(hours)
	peak := peakHour(hours)
	switch {
	case total > 0 && 5*int64(len(hours))*slices.Min(hours) >= 3*total:
		return lighthouse
	case peak >= 1 && peak <= 3:
		return philosopher
	case 4*sum(hours[:6]) > total:
		return nightOwl
	case peak < 11:
		return earlyBird
	}
	return sunbeam
}

// minRhythmDays is how many active days a year needs before its rhythm says
// anything.
const minRhythmDays = 14

// rhythmOf is the shape of the year's days, first match winning: a weekend
// warrior types at least 40% of it on Saturday and Sunday, a sprinter's
// busiest tenth of active days holds at least 40% of the turns, and a steady
// stream is active on at least 75% of the days from the first listed to the
// last. A year with fewer than 14 active days, or none of these, has no rhythm.
func rhythmOf(r daemon.StatsReport) (archetype, bool) {
	if r.Totals.ActiveDays < minRhythmDays {
		return archetype{}, false
	}
	var typed, weekend int64
	for day, hours := range r.Punchcard {
		typed += sum(hours)
		if day >= 5 {
			weekend += sum(hours)
		}
	}
	if typed > 0 && 5*weekend >= 2*typed {
		return weekendWarrior, true
	}
	var active []int64
	for _, d := range r.Days {
		if d.Turns > 0 {
			active = append(active, d.Turns)
		}
	}
	if len(active) == 0 {
		return archetype{}, false
	}
	slices.Sort(active)
	slices.Reverse(active)
	busiest := max(1, (len(active)+5)/10)
	if turns := sum(active); turns > 0 && 5*sum(active[:busiest]) >= 2*turns {
		return sprinter, true
	}
	first, _ := time.Parse(daemon.StatsDateLayout, r.Days[0].Date)
	last, _ := time.Parse(daemon.StatsDateLayout, r.Days[len(r.Days)-1].Date)
	if span := int(last.Sub(first).Hours()/24) + 1; 4*len(active) >= 3*span {
		return steadyStream, true
	}
	return archetype{}, false
}

// badges are what the year earned besides its chronotype: its rhythm, and the
// conductor's, for at least one subagent per session someone started.
func badges(r daemon.StatsReport) []archetype {
	var earned []archetype
	if rhythm, ok := rhythmOf(r); ok {
		earned = append(earned, rhythm)
	}
	t := r.Totals
	if t.Subagents >= max(1, t.Sessions-t.Subagents) {
		earned = append(earned, conductor)
	}
	return earned
}

// badgeNames is the badges as one line: "the steady stream · the conductor".
func badgeNames(earned []archetype) string {
	names := make([]string, 0, len(earned))
	for _, b := range earned {
		names = append(names, b.name)
	}
	return strings.Join(names, " · ")
}

func sum(values []int64) int64 {
	var total int64
	for _, v := range values {
		total += v
	}
	return total
}

// peakHour is the busiest hour, the earliest of a tie.
func peakHour(hours []int64) int {
	return slices.Index(hours, slices.Max(hours))
}

// hourName is an hour of the day as a clock says it: 12am, 5pm.
func hourName(hour int) string {
	suffix := "am"
	if hour >= 12 {
		suffix = "pm"
	}
	if hour%12 == 0 {
		return "12" + suffix
	}
	return strconv.Itoa(hour%12) + suffix
}

var weekdays = []string{"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}

// favouriteWeekday is the weekday with the most typed messages, Monday first
// on a tie, as the punchcard counts them.
func favouriteWeekday(punchcard [][]int64) string {
	best, most := 0, int64(-1)
	for day, hours := range punchcard {
		if n := sum(hours); n > most {
			best, most = day, n
		}
	}
	return weekdays[best]
}

// dayName is a StatsDay's date as the cards say it: "5 november".
func dayName(date string) string {
	day, err := time.Parse(daemon.StatsDateLayout, date)
	if err != nil {
		return date
	}
	return strings.ToLower(day.Format("2 January"))
}

// grouped is a count with its thousands marked: 7,207.
func grouped(n int64) string {
	digits := strconv.FormatInt(n, 10)
	sign := ""
	if n < 0 {
		sign, digits = "-", digits[1:]
	}
	var b strings.Builder
	for i, r := range digits {
		if i > 0 && (len(digits)-i)%3 == 0 {
			b.WriteByte(',')
		}
		b.WriteRune(r)
	}
	return sign + b.String()
}

// scale is a large count's unit: the number under it with one decimal, and the
// word for it. Counts under a hundred thousand have none.
type scale struct {
	divisor     float64
	short, word string
}

var scales = []scale{
	{1e12, "t", "trillion"},
	{1e9, "b", "billion"},
	{1e6, "m", "million"},
	{1e3, "k", "thousand"},
}

// scaleOf is the unit a count is said in, and false when it is said whole.
func scaleOf(n int64) (scale, bool) {
	for _, s := range scales {
		if float64(n) >= s.divisor*0.9995 && (s.divisor > 1e3 || n >= 100_000) {
			return s, true
		}
	}
	return scale{}, false
}

// short is a count in at most five characters: 99.6m, 48.0b, 7,207.
func short(n int64) string {
	if s, ok := scaleOf(n); ok {
		return fmt.Sprintf("%.1f%s", float64(n)/s.divisor, s.short)
	}
	return grouped(n)
}

// percent is part of whole to one decimal, or 0 when whole is.
func percent(part, whole int64) float64 {
	if whole <= 0 {
		return 0
	}
	return math.Round(1000*float64(part)/float64(whole)) / 10
}

// toolName is a tool as a sentence says it: web_search is "web search".
func toolName(name string) string {
	return strings.NewReplacer("_", " ", ".", " ", "/", " ").Replace(name)
}

// favouriteTool is the busiest tool that is not python, and false when there
// was none.
func favouriteTool(tools []daemon.StatsTool) (daemon.StatsTool, bool) {
	for _, tool := range tools {
		if tool.Name != "python" {
			return tool, true
		}
	}
	return daemon.StatsTool{}, false
}

// folder is a workspace's last segment: what a person calls the project.
func folder(path string) string {
	if base := filepath.Base(path); base != "." && base != string(filepath.Separator) {
		return base
	}
	return path
}

// thoughtDays is how many days providers reported spending on reasoning.
func thoughtDays(ms int64) float64 { return float64(ms) / float64(24*time.Hour/time.Millisecond) }

// warAndPeace is about how many words Tolstoy's novel runs to, in tokens.
const warAndPeace = 780_000

// metOn is the day this daemon first remembers a turn, in the clock the
// report was counted on.
func metOn(r daemon.StatsReport) (time.Time, bool) {
	if r.FirstActivityAt == nil {
		return time.Time{}, false
	}
	at, err := time.Parse(time.RFC3339, *r.FirstActivityAt)
	if err != nil {
		return time.Time{}, false
	}
	return at.In(time.FixedZone("report", int(r.UtcOffsetMinutes)*60)), true
}

// fact is an extension fact's value, and false when no extension reported it.
func fact(r daemon.StatsReport, id string) (int64, bool) {
	for _, f := range r.ExtensionFacts {
		if f.ID == id {
			return f.Value, true
		}
	}
	return 0, false
}
