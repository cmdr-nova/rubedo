package stats

import (
	"context"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/screens/screenstate"

	tea "charm.land/bubbletea/v2"
)

// CloseMsg leaves /stats or /wrapped for the screen they were opened from.
type CloseMsg struct{}

// allTime is the scope a report covers when it has no year.
const allTime = 0

type statsLoadedMsg struct {
	Err    error
	Report daemon.StatsReport
	Gen    int
	Year   int
}

// refreshMsg reads a scope again while the daemon still gathers its counts.
type refreshMsg struct{ Gen, Year int }

// refreshEvery is how often /stats reads a report again while the daemon still
// gathers the counts it is made from.
const refreshEvery = 2 * time.Second

// Model is /stats: what the daemon remembers for this year or all time, as
// tiles, a calendar, the hours and weekdays, and the busiest of each list.
type Model struct {
	screenstate.PageStatus

	Conn *daemon.Connection
	// reports are the reads so far by scope, so switching back is instant.
	reports map[int]daemon.StatsReport
	// scroll is shared with the page's list, which clamps it to what it drew.
	scroll *int
	// year is the scope on screen, thisYear or allTime.
	year, thisYear int
}

// New opens /stats on a year; tab switches it to all time and back.
func New(conn *daemon.Connection, year int) Model {
	return Model{
		Conn:       conn,
		PageStatus: screenstate.NewPageStatus(true),
		reports:    map[int]daemon.StatsReport{},
		scroll:     new(0),
		year:       year,
		thisYear:   year,
	}
}

func (m *Model) SetSize(width, height int) { m.PageStatus.SetSize(width, height) }

func (m *Model) Init() tea.Cmd { return m.loadCmd(m.Generation, m.year) }

// ClockOffset is how far ahead of UTC the terminal's clock runs, in minutes:
// where its days, hours and years begin.
func ClockOffset() int {
	_, seconds := time.Now().Zone()
	return seconds / 60
}

func (m *Model) loadCmd(gen, year int) tea.Cmd {
	conn := m.Conn
	return func() tea.Msg {
		report, err := daemon.GetStats(context.Background(), conn, year, ClockOffset())
		if err != nil {
			err = screenstate.ReadError{Cause: err}
		}
		return statsLoadedMsg{Report: report, Err: err, Gen: gen, Year: year}
	}
}

// load reads the scope on screen again, dropping any read still in flight.
func (m *Model) load() tea.Cmd {
	m.Loading, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	return m.loadCmd(m.Generation, m.year)
}

// switchScope moves between the year and all time. A scope read before shows
// at once; one not read yet is read.
func (m *Model) switchScope() tea.Cmd {
	if m.year == allTime {
		m.year = m.thisYear
	} else {
		m.year = allTime
	}
	*m.scroll = 0
	if report, ok := m.reports[m.year]; ok {
		m.Loading, m.Error = false, ""
		m.Generation = screenstate.NextGeneration()
		return m.refreshWhileGathering(report)
	}
	return m.load()
}

// refreshWhileGathering reads the scope on screen again in a while, if report
// says the daemon is still gathering its counts.
func (m *Model) refreshWhileGathering(report daemon.StatsReport) tea.Cmd {
	if report.Progress == nil {
		return nil
	}
	msg := refreshMsg{Gen: m.Generation, Year: m.year}
	return tea.Tick(refreshEvery, func(time.Time) tea.Msg { return msg })
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case statsLoadedMsg:
		// A failed read keeps the report it last drew.
		if m.Settle(msg.Gen, msg.Err, &m.Loading) {
			m.reports[msg.Year] = msg.Report
			return *m, m.refreshWhileGathering(msg.Report)
		}
	case refreshMsg:
		// A read the person started, or a scope switched away from, wins.
		if msg.Gen == m.Generation && msg.Year == m.year && !m.Loading {
			return *m, m.loadCmd(m.Generation, m.year)
		}
	case tea.KeyPressMsg:
		return *m, m.key(msg)
	}
	return *m, nil
}

func (m *Model) key(msg tea.KeyPressMsg) tea.Cmd {
	page := max(1, m.Height-6)
	switch msg.String() {
	case "esc", "ctrl+c":
		return func() tea.Msg { return CloseMsg{} }
	case "ctrl+r":
		if !m.Loading {
			return m.load()
		}
	case "tab", "shift+tab":
		return m.switchScope()
	case "up", "ctrl+p":
		*m.scroll = max(0, *m.scroll-1)
	case "down", "ctrl+n":
		*m.scroll++
	case "pgup":
		*m.scroll = max(0, *m.scroll-page)
	case "pgdown", "space":
		*m.scroll += page
	case "home":
		*m.scroll = 0
	case "end":
		*m.scroll = 1 << 20
	}
	return nil
}

// report is the read for the scope on screen, and false before one arrived.
func (m *Model) report() (daemon.StatsReport, bool) {
	report, ok := m.reports[m.year]
	return report, ok
}

func (m *Model) Page() terminalui.Page { return m.PageWithFooter(chrome.FooterLine) }

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	return m.footer(render, width)
}
