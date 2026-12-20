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

// chronotype is what the hours someone writes in say about them.
type chronotype struct {
	name, tagline, face string
}

// The four chronotypes, in the order chronotypeOf tests for them.
var (
	lighthouse = chronotype{"the lighthouse", "always on, any hour, any tide", "✧(˶ᵔ ᵕ ᵔ˶)✧"}
	nightOwl   = chronotype{"the night owl", "your best ideas show up after midnight", "(っ˘ω˘ς )"}
	earlyBird  = chronotype{"the early bird", "coffee in one hand, prompt in the other", "( ˘▽˘)っ旦"}
	sunbeam    = chronotype{"the sunbeam", "a daytime builder through and through", "☼(•‿•)"}
)

// chronotypeOf reads typed messages by hour: a lighthouse has no hour under
// 60% of the mean, a night owl writes more than a quarter of them between
// midnight and 6am, an early bird peaks before 11am, and everyone else is a
// sunbeam.
func chronotypeOf(hours []int64) chronotype {
	total := sum(hours)
	if total == 0 {
		return sunbeam
	}
	mean := float64(total) / float64(len(hours))
	switch {
	case float64(slices.Min(hours)) > 0.6*mean:
		return lighthouse
	case float64(sum(hours[:6]))/float64(total) > 0.25:
		return nightOwl
	case peakHour(hours) < 11:
		return earlyBird
	}
	return sunbeam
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
