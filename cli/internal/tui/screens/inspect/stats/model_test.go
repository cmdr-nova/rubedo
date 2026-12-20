package stats

import (
	"strings"
	"testing"
	"unicode"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/rivo/uniseg"
)

func TestChronotypeReadsTheHoursSomeoneWritesIn(t *testing.T) {
	flat := func(v int64) []int64 {
		hours := make([]int64, 24)
		for i := range hours {
			hours[i] = v
		}
		return hours
	}
	owl, bird, sun := flat(1), flat(1), flat(1)
	for hour := range 6 {
		owl[hour] = 20
	}
	bird[8], sun[15] = 40, 40
	for name, test := range map[string]struct {
		hours []int64
		want  chronotype
	}{
		"no hour far below the mean": {flat(10), lighthouse},
		"a third of it before 6am":   {owl, nightOwl},
		"busiest at 8am":             {bird, earlyBird},
		"busiest at 3pm":             {sun, sunbeam},
		"nothing typed at all":       {flat(0), sunbeam},
	} {
		if got := chronotypeOf(test.hours); got != test.want {
			t.Errorf("%s: %s, want %s", name, got.name, test.want.name)
		}
	}
}

func TestStoryLeavesOutWhatTheYearHadNoneOf(t *testing.T) {
	names := func(cards []card) string {
		var out []string
		for _, c := range cards {
			out = append(out, c.name)
		}
		return strings.Join(out, " ")
	}
	full := fixtureWrapped()
	if got, want := names(story(full)), "intro messages tokens cache model chronotype streak python agents home made bloopers kaomoji finale mascot"; got != want {
		t.Fatalf("cards %q, want %q", got, want)
	}
	sparse := fixtureWrapped()
	sparse.Report.Totals.Subagents, sparse.Report.Totals.InputTokens = 0, 0
	sparse.Report.Models, sparse.Report.Workspaces, sparse.Report.ExtensionFacts = nil, nil, nil
	sparse.Kaomoji = nil
	if got, want := names(story(sparse)), "intro messages tokens chronotype streak python bloopers finale mascot"; got != want {
		t.Fatalf("cards %q, want %q", got, want)
	}
}

// player is the fixture's story with its first card open.
func player() Player {
	p := PlayerFor(nil, fixtureWrapped())
	p.SetSize(100, 30)
	return p
}

func press(p Player, key tea.KeyPressMsg) (Player, tea.Msg) {
	p, cmd := p.Update(key)
	if cmd == nil {
		return p, nil
	}
	return p, cmd()
}

func TestPlayerPlaysEachCardThenWaitsOnTheLast(t *testing.T) {
	p := player()
	tick := func(n int) {
		for range n {
			p, _ = p.Update(frameMsg{Gen: p.Generation})
		}
	}
	tick(framesIn(6e9) - 1)
	if p.at != 0 {
		t.Fatal("the intro moved on before it played")
	}
	tick(1)
	if p.at != 1 || p.frame != 0 {
		t.Fatalf("the intro did not hand over to the next card: at %d frame %d", p.at, p.frame)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: 'p', Text: "p"})
	tick(1000)
	if p.at != 1 {
		t.Fatal("a paused card moved on")
	}
	p, _ = press(p, tea.KeyPressMsg{Code: 'p', Text: "p"})
	p.show(len(p.cards) - 1)
	tick(1000)
	if p.at != len(p.cards)-1 {
		t.Fatal("the last card moved on")
	}
	// A tick from a player that closed and opened again is not this one's.
	before := p.clock
	p, cmd := p.Update(frameMsg{Gen: p.Generation - 1})
	if p.clock != before || cmd != nil {
		t.Fatal("a stale frame moved the player")
	}
}

func TestPlayerKeysMoveThroughTheStoryAndOutOfIt(t *testing.T) {
	p := player()
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyRight})
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeySpace, Text: " "})
	if p.at != 2 {
		t.Fatalf("→ and space reached card %d, want 2", p.at)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyLeft})
	if p.at != 1 {
		t.Fatalf("← reached card %d, want 1", p.at)
	}
	if _, msg := press(p, tea.KeyPressMsg{Code: 's', Text: "s"}); msg != nil {
		t.Fatal("s opened /stats before the story ended")
	}
	p.show(len(p.cards) - 2)
	if _, msg := press(p, tea.KeyPressMsg{Code: 's', Text: "s"}); msg != (OpenStatsMsg{Year: 2026}) {
		t.Fatalf("s on the finale sent %#v", msg)
	}
	p, _ = press(p, tea.KeyPressMsg{Code: tea.KeyEnter})
	if p.at != len(p.cards)-1 {
		t.Fatal("enter on the finale did not show the last card")
	}
	if _, msg := press(p, tea.KeyPressMsg{Code: tea.KeyEnter}); msg != (OpenStatsMsg{Year: 2026}) {
		t.Fatalf("enter on the last card sent %#v", msg)
	}
	if p, _ = press(p, tea.KeyPressMsg{Code: 'r', Text: "r"}); p.at != 0 {
		t.Fatal("r on the last card did not replay")
	}
	for _, key := range []tea.KeyPressMsg{{Code: tea.KeyEscape}, {Code: 'q', Text: "q"}} {
		if _, msg := press(p, key); msg != (CloseMsg{}) {
			t.Fatalf("%s sent %#v, want the player closed", key, msg)
		}
	}
}

func TestPlayerWaitsForAYearStillCountedAndPlaysAnOlderSnapshot(t *testing.T) {
	p := NewPlayer(nil, 2026)
	p.SetSize(100, 30)
	counting := fixtureWrapped()
	counting.Status, counting.Report, counting.Kaomoji = daemon.WrappedComputing, nil, nil
	p, cmd := p.Update(wrappedLoadedMsg{Gen: p.Generation, State: counting})
	if p.playing() || !p.waiting() || cmd == nil {
		t.Fatal("a year still counted did not wait and ask again")
	}
	if !strings.Contains(ansi.Strip(p.ViewWithFooter(footerOf)), "counting up your year") {
		t.Fatal("the wait is not on screen")
	}
	older := fixtureWrapped()
	older.Status = daemon.WrappedComputing
	p = NewPlayer(nil, 2026)
	p, _ = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: older})
	if !p.playing() {
		t.Fatal("the previous snapshot was not played while the daemon counts again")
	}
}

// footerOf draws a footer without recording where its hints are.
func footerOf(width int, hints []chrome.Hint, status string, urgent bool) string {
	return status
}

// Every kaomoji a card draws is measured the same by the terminal width
// functions and holds no mark that combines with the cell before it, so a
// card never misaligns; one the daemon counted is drawn without escapes.
func TestKaomojiMeasureTheSameEverywhere(t *testing.T) {
	var faces []string
	for _, c := range story(fixtureWrapped()) {
		faces = append(faces, c.faces...)
	}
	for _, kind := range []chronotype{lighthouse, nightOwl, earlyBird, sunbeam} {
		faces = append(faces, kind.face)
	}
	p := NewPlayer(nil, 2026)
	faces = append(faces, p.pause().faces...)
	p.Error = "failed"
	faces = append(faces, p.pause().faces...)
	for _, face := range faces {
		if a, u := ansi.StringWidth(face), uniseg.StringWidth(face); a != u || a > cardWidth {
			t.Errorf("%q is %d cells to ansi and %d to uniseg", face, a, u)
		}
		for _, r := range face {
			if unicode.Is(unicode.Mn, r) || unicode.IsControl(r) {
				t.Errorf("%q holds %U, which combines or controls", face, r)
			}
		}
	}
	if got := kaomojiText("(\x1b[31m•\x1b[0mᴗ•)\n"); strings.ContainsAny(got, "\x1b\n") {
		t.Errorf("a counted kaomoji kept its escapes: %q", got)
	}
}

// The last card links the handle for terminals that follow OSC 8 and still
// reads as the handle where they do not.
func TestMascotCardLinksTheHandle(t *testing.T) {
	text := strings.Join(mascotCard().lines, "\n")
	if !strings.Contains(text, ansi.SetHyperlink(mascotURL, "")) || !strings.Contains(ansi.Strip(text), "@albedo.sh on bluesky") {
		t.Fatalf("the handle is not a readable link: %q", text)
	}
}

func TestStatsKeepsEachScopesReadAndDropsStaleReplies(t *testing.T) {
	m := New(nil, 2026)
	m.SetSize(100, 30)
	year := fixtureReport()
	m, _ = m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Report: year})
	stale := m.Generation
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if m.year != allTime || cmd == nil || !m.Loading {
		t.Fatal("tab did not read all time")
	}
	m, _ = m.Update(statsLoadedMsg{Gen: stale, Year: 2026, Report: daemon.StatsReport{}})
	if _, ok := m.report(); ok {
		t.Fatal("a reply for the year was taken as all time")
	}
	m, cmd = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
	if report, ok := m.report(); cmd != nil || !ok || report.Totals.Sessions != year.Totals.Sessions || m.Loading {
		t.Fatal("switching back did not show the year read before at once")
	}
}
