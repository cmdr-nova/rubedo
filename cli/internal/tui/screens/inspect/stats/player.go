package stats

import (
	"context"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient"
	"albedo/cli/internal/tui/screens/screenstate"

	tea "charm.land/bubbletea/v2"
)

// OpenStatsMsg asks for /stats on the year a wrapped covered.
type OpenStatsMsg struct{ Year int }

// frameEvery is how often the player draws while it is open.
const frameEvery = 60 * time.Millisecond

// framesIn is how many frames d plays for.
func framesIn(d time.Duration) int { return int(d / frameEvery) }

// pollEvery is how long the player waits before asking again for a year the
// daemon is still counting, and pollLimit how many times it asks.
const (
	pollEvery = 2 * time.Second
	pollLimit = 150
)

// copiedFor is how long the footer says the summary was copied.
const copiedFor = 2 * time.Second

// defaultSeconds is how long a card plays when it does not say.
const defaultSeconds = 8

type (
	wrappedLoadedMsg struct {
		Err   error
		State daemon.WrappedState
		Gen   int
	}
	frameMsg struct{ Gen int }
	pollMsg  struct{ Gen int }
	// seenMsg is the answer to marking the year seen, which changes nothing
	// on screen: a mark that failed is offered again at the next start.
	seenMsg struct{}
)

// Player is /wrapped: a year's facts as story cards that play one after
// another, with a progress line, numbers that count up and small animations.
type Player struct {
	screenstate.PageStatus

	Conn *daemon.Connection
	// tick schedules asking again for a year still being counted; nil is the
	// real clock.
	tick  screenstate.TickFunc
	state *daemon.WrappedState
	cards []card
	// at is the card on screen, frame the frames since it opened and clock
	// the frames since the player did.
	at, frame, clock int
	polls            int
	year             int
	// copiedUntil is the clock the footer stops saying the summary was copied.
	copiedUntil int
	paused      bool
	// greeting is whether the player opened by itself at startup, where esc
	// skips a year still being counted rather than closing a replay.
	greeting bool
}

// NewPlayer opens /wrapped on a year and reads it.
func NewPlayer(conn *daemon.Connection, year int) Player {
	return Player{Conn: conn, PageStatus: screenstate.NewPageStatus(true), year: year}
}

// PlayerFor opens /wrapped on a year already read, as the greeting at startup
// does.
func PlayerFor(conn *daemon.Connection, state daemon.WrappedState) Player {
	p := Player{Conn: conn, PageStatus: screenstate.NewPageStatus(false), year: int(state.Year)}
	p.accept(state)
	return p
}

// GreetingFor opens /wrapped at startup on a year already read: its story,
// or while the daemon still counts it, a card that says how far it has got
// and rolls into the story once it is ready. tick schedules asking again.
func GreetingFor(conn *daemon.Connection, state daemon.WrappedState, tick screenstate.TickFunc) Player {
	p := PlayerFor(conn, state)
	p.greeting, p.tick = true, tick
	return p
}

// Played reports whether the story has been on screen.
func (p *Player) Played() bool { return p.playing() }

// Greeting reports whether the player opened by itself at startup.
func (p *Player) Greeting() bool { return p.greeting }

func (p *Player) SetSize(width, height int) { p.PageStatus.SetSize(width, height) }

func (p *Player) Init() tea.Cmd {
	switch {
	case p.state == nil:
		return tea.Batch(p.loadCmd(p.Generation), p.tickCmd())
	case p.waiting():
		return tea.Batch(p.pollCmd(), p.tickCmd())
	}
	return tea.Batch(p.markSeen(), p.tickCmd())
}

// pollCmd asks again for the year a while from now.
func (p *Player) pollCmd() tea.Cmd {
	gen := p.Generation
	return screenstate.After(p.tick, pollEvery, func(time.Time) tea.Msg { return pollMsg{Gen: gen} })
}

func (p *Player) loadCmd(gen int) tea.Cmd {
	conn, year := p.Conn, p.year
	return func() tea.Msg {
		state, err := daemon.GetWrapped(context.Background(), conn, year, ClockOffset())
		if err != nil {
			err = screenstate.ReadError{Cause: err}
		}
		return wrappedLoadedMsg{State: state, Err: err, Gen: gen}
	}
}

func (p *Player) tickCmd() tea.Cmd {
	gen := p.Generation
	return tea.Tick(frameEvery, func(time.Time) tea.Msg { return frameMsg{Gen: gen} })
}

// accept takes a read: a report to play, the previous one while the daemon
// counts again, or nothing yet.
func (p *Player) accept(state daemon.WrappedState) {
	p.state = &state
	if state.Report != nil && p.cards == nil {
		p.cards = story(state)
		p.at, p.frame = 0, 0
	}
}

// SameProgress reports whether two reads say the daemon has got as far.
func SameProgress(a, b *daemon.WrappedProgress) bool {
	return a == nil && b == nil || a != nil && b != nil && *a == *b
}

// playing reports whether there are cards on screen.
func (p *Player) playing() bool { return len(p.cards) > 0 }

// waiting reports whether the daemon is still counting a year with nothing to
// show yet.
func (p *Player) waiting() bool {
	return !p.playing() && p.Error == "" && (p.state == nil || p.state.Status == daemon.WrappedComputing)
}

// markSeen tells the daemon the year was shown, once its first card is on
// screen, so no other client greets with it again.
func (p *Player) markSeen() tea.Cmd {
	if !p.playing() || p.state.Seen {
		return nil
	}
	p.state.Seen = true
	conn, year := p.Conn, int(p.state.Year)
	return func() tea.Msg {
		_ = daemon.MarkWrappedSeen(context.Background(), conn, year)
		return seenMsg{}
	}
}

func (p *Player) Update(msg tea.Msg) (Player, tea.Cmd) {
	switch msg := msg.(type) {
	case wrappedLoadedMsg:
		return *p, p.loaded(msg)
	case pollMsg:
		if msg.Gen == p.Generation && p.waiting() {
			return *p, p.loadCmd(p.Generation)
		}
	case frameMsg:
		if msg.Gen != p.Generation {
			return *p, nil
		}
		p.advance()
		return *p, p.tickCmd()
	case tea.KeyPressMsg:
		return *p, p.key(msg.String())
	case tea.MouseClickMsg:
		if msg.Button == tea.MouseLeft && p.playing() {
			if msg.X < p.Width/3 {
				p.show(p.at - 1)
			} else {
				p.show(p.at + 1)
			}
		}
	}
	return *p, nil
}

func (p *Player) loaded(msg wrappedLoadedMsg) tea.Cmd {
	if !p.Settle(msg.Gen, msg.Err, &p.Loading) {
		return nil
	}
	// A count that is getting somewhere is waited for however long it takes.
	if p.state != nil && !SameProgress(p.state.Progress, msg.State.Progress) {
		p.polls = 0
	}
	p.accept(msg.State)
	switch {
	case p.playing():
		return p.markSeen()
	case msg.State.Status == daemon.WrappedComputing && p.polls < pollLimit:
		p.polls++
		return p.pollCmd()
	case msg.State.Status == daemon.WrappedComputing:
		p.Error = "this is taking longer than usual"
	case msg.State.Failure != nil:
		p.Error = msg.State.Failure.Detail
	default:
		p.Error = "there's nothing to wrap for this year"
	}
	return nil
}

// advance moves the clock a frame, and to the next card once this one has
// played, unless paused or it is the last.
func (p *Player) advance() {
	p.clock++
	if !p.playing() {
		return
	}
	p.frame++
	if !p.paused && p.at < len(p.cards)-1 && p.frame >= p.cards[p.at].frames() {
		p.show(p.at + 1)
	}
}

// show opens card i, if there is one, from its start.
func (p *Player) show(i int) {
	if i < 0 || i >= len(p.cards) || i == p.at {
		return
	}
	p.at, p.frame = i, 0
}

// last reports whether the card on screen is one of the two that end the
// story, which offer /stats, a replay and the summary to copy.
func (p *Player) last() bool { return p.playing() && p.at >= len(p.cards)-2 }

func (p *Player) key(key string) tea.Cmd {
	if p.last() {
		if cmd, ok := p.endingKey(key); ok {
			return cmd
		}
	}
	switch key {
	case "esc", "q", "ctrl+c":
		return func() tea.Msg { return CloseMsg{} }
	case "r":
		if p.Error != "" && !p.playing() {
			p.Error, p.Loading, p.polls = "", true, 0
			p.Generation = screenstate.NextGeneration()
			return tea.Batch(p.loadCmd(p.Generation), p.tickCmd())
		}
	case "enter", "right", "l", "space":
		p.show(p.at + 1)
	case "left", "h":
		p.show(p.at - 1)
	case "p":
		p.paused = !p.paused
	}
	return nil
}

// endingKey is what the two cards that end the story do with a key: open
// /stats, copy the summary or replay, and enter on the last opens /stats.
func (p *Player) endingKey(key string) (tea.Cmd, bool) {
	switch {
	case key == "s", key == "enter" && p.at == len(p.cards)-1:
		return p.openStats(), true
	case key == "c":
		p.copiedUntil = p.clock + framesIn(copiedFor)
		return terminalclient.CopyText(summary(*p.state)), true
	case key == "r":
		p.show(0)
		return nil, true
	}
	return nil, false
}

func (p *Player) openStats() tea.Cmd {
	year := p.year
	return func() tea.Msg { return OpenStatsMsg{Year: year} }
}
