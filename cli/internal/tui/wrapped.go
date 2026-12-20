package tui

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	statsscreen "albedo/cli/internal/tui/screens/inspect/stats"
	"albedo/cli/internal/tui/screens/screenstate"
)

// The greeting asks again this often while the daemon counts the year, and
// gives up after this many tries.
const (
	greetingPollEvery = 5 * time.Second
	greetingPollLimit = 120
)

// wrappedGreeting is the startup check for a year's wrapped nobody has seen.
type wrappedGreeting struct {
	gen, polls int
	// start is the screen the client opened on, and takeover whether the
	// answer may still open the player over it: only a first answer that
	// finds that screen untouched does.
	start    AppState
	takeover bool
}

type (
	wrappedGreetingMsg struct {
		Err   error
		State daemon.WrappedState
		Gen   int
	}
	wrappedGreetingPollMsg struct{ Gen int }
)

// greetWrapped asks the daemon at startup whether this year's wrapped waits to
// be shown. A daemon without stats has no wrapped, and says nothing.
func (m *Workspace) greetWrapped() tea.Cmd {
	if m.StandaloneLogin || !daemon.StatsSupported(m.Conn) {
		return nil
	}
	m.greeting = wrappedGreeting{
		gen:      screenstate.NextGeneration(),
		start:    m.State,
		takeover: !m.nested && (m.State == AppStateChat || m.State == AppStateSessionPicker),
	}
	return m.readGreeting()
}

func (m *Workspace) readGreeting() tea.Cmd {
	conn, gen := m.Conn, m.greeting.gen
	return func() tea.Msg {
		state, err := daemon.GetWrapped(context.Background(), conn, time.Now().Year(), statsscreen.ClockOffset())
		return wrappedGreetingMsg{State: state, Err: err, Gen: gen}
	}
}

func (m *Workspace) handleWrappedGreeting(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case wrappedGreetingMsg:
		if msg.Gen != m.greeting.gen {
			return nil, true
		}
		return m.greeted(msg), true
	case wrappedGreetingPollMsg:
		if msg.Gen != m.greeting.gen {
			return nil, true
		}
		return m.readGreeting(), true
	}
	return nil, false
}

// greeted opens the player on a ready year nobody has seen, if the screen the
// client started on is still untouched. A year still being counted is asked
// for again quietly, and once ready gets a notice rather than the screen.
func (m *Workspace) greeted(msg wrappedGreetingMsg) tea.Cmd {
	state := msg.State
	switch {
	case msg.Err != nil || !state.Available || state.Seen || state.Status == daemon.WrappedFailed:
		return nil
	case state.Status == daemon.WrappedComputing || state.Report == nil:
		if m.greeting.polls >= greetingPollLimit {
			return nil
		}
		m.greeting.polls++
		m.greeting.takeover = false
		gen := m.greeting.gen
		return m.Tick(greetingPollEvery, func(time.Time) tea.Msg { return wrappedGreetingPollMsg{Gen: gen} })
	case m.greeting.takeover && m.State == m.greeting.start && (m.State != AppStateChat || m.Chat.currentDraft().text == ""):
		return m.playWrapped(statsscreen.PlayerFor(m.Conn, state))
	}
	m.AddNotice(fmt.Sprintf("your %d wrapped is ready ✧ /wrapped", state.Year))
	return nil
}

// wrappedYear is the year /wrapped replays: this one in December, when it is
// offered, and the one before until then.
func wrappedYear(now time.Time) int {
	if now.Month() == time.December {
		return now.Year()
	}
	return now.Year() - 1
}

// openStats opens /stats on a year, this one for 0.
func (m *Workspace) openStats(year int) tea.Cmd {
	if year == 0 {
		year = time.Now().Year()
	}
	m.rememberRecapReturn()
	m.Stats = statsscreen.New(m.Conn, year)
	return m.openScreen(AppStateStats, &m.Stats)
}

// openWrapped replays the year's wrapped, which also settles the greeting.
func (m *Workspace) openWrapped() tea.Cmd {
	return m.playWrapped(statsscreen.NewPlayer(m.Conn, wrappedYear(time.Now())))
}

// invokeWrappedCommand is /wrapped with an optional year: the year's wrapped,
// or the one /wrapped plays without one.
func (m *Workspace) invokeWrappedCommand(args string) tea.Cmd {
	args = strings.TrimSpace(args)
	if args == "" {
		return m.openWrapped()
	}
	year, err := strconv.Atoi(args)
	if err != nil || year < 2000 || year > 9999 {
		m.AddError("/wrapped takes a year, like /wrapped " + strconv.Itoa(wrappedYear(time.Now())) + ".")
		return nil
	}
	return m.playWrapped(statsscreen.NewPlayer(m.Conn, year))
}

func (m *Workspace) playWrapped(player statsscreen.Player) tea.Cmd {
	m.greeting.gen = screenstate.NextGeneration()
	m.rememberRecapReturn()
	m.Wrapped = player
	return m.openScreen(AppStateWrapped, &m.Wrapped)
}

// rememberRecapReturn keeps the screen /stats and /wrapped were opened from,
// and keeps it while one opens the other.
func (m *Workspace) rememberRecapReturn() {
	if m.State != AppStateStats && m.State != AppStateWrapped {
		m.recapReturn = m.State
	}
}
