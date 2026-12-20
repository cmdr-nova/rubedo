package stats

import (
	"encoding/json"
	"errors"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/testwire"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// fixtureReport is the contract's year of real use.
func fixtureReport() daemon.StatsReport {
	var report daemon.StatsReport
	if err := json.Unmarshal(testwire.StatsReport, &report); err != nil {
		panic(err)
	}
	return report
}

// fixtureWrapped is the contract's wrapped for that year, ready and unseen.
func fixtureWrapped() daemon.WrappedState {
	var state daemon.WrappedState
	if err := json.Unmarshal(testwire.WrappedState, &state); err != nil {
		panic(err)
	}
	return state
}

// statsShot draws /stats after these messages, from a screen that read the
// fixture for its year.
func statsShot(edit func(*daemon.StatsReport), msgs ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := New(nil, 2026)
		m.SetSize(width, height)
		report := fixtureReport()
		if edit != nil {
			edit(&report)
		}
		m, _ = m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Report: report})
		for _, msg := range msgs {
			m, _ = m.Update(msg)
		}
		return m.View()
	}
}

func init() {
	down := tea.KeyPressMsg{Code: tea.KeyPgDown}
	tuishots.Register("stats",
		tuishots.State{Name: "year", View: statsShot(nil)},
		tuishots.State{Name: "scrolled", View: statsShot(nil, down)},
		tuishots.State{Name: "bottom", View: statsShot(nil, tea.KeyPressMsg{Code: tea.KeyEnd})},
		tuishots.State{Name: "all-time-loading", View: statsShot(nil, tea.KeyPressMsg{Code: tea.KeyTab})},
		tuishots.State{Name: "all-time", View: func(width, height int) string {
			m := New(nil, 2026)
			m.SetSize(width, height)
			m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyTab})
			report := fixtureReport()
			report.Year = nil
			m, _ = m.Update(statsLoadedMsg{Gen: m.Generation, Year: allTime, Report: report})
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil, 2026)
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "gathering", View: statsShot(func(r *daemon.StatsReport) {
			r.Progress = &daemon.WrappedProgress{Phase: daemon.ProgressGathering, Done: 7_940, Total: 12_600}
		})},
		tuishots.State{Name: "empty", View: statsShot(func(r *daemon.StatsReport) {
			r.Totals = daemon.StatsTotals{}
			r.Days = nil
		})},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil, 2026)
			m.SetSize(width, height)
			m, _ = m.Update(statsLoadedMsg{Gen: m.Generation, Year: 2026, Err: errors.New("the running daemon needs an update for this command")})
			return m.View()
		}},
	)
}

// playerShot draws the wrapped card named, frame frames after it opened.
func playerShot(name string, frame int, edit func(*Player)) func(width, height int) string {
	return func(width, height int) string {
		p := PlayerFor(nil, fixtureWrapped())
		p.SetSize(width, height)
		for i, c := range p.cards {
			if c.name == name {
				p.at = i
			}
		}
		p.frame, p.clock = frame, frame
		if edit != nil {
			edit(&p)
		}
		return p.ViewWithFooter(chrome.FooterLine)
	}
}

// settled is long after every card's animations ended.
const settled = 60

func init() {
	var states []tuishots.State
	for _, c := range story(fixtureWrapped()) {
		states = append(states, tuishots.State{Name: c.name, View: playerShot(c.name, settled, nil)})
	}
	states = append(states,
		tuishots.State{Name: "messages-counting", View: playerShot("messages", 6, nil)},
		tuishots.State{Name: "model-growing", View: playerShot("model", 12, nil)},
		tuishots.State{Name: "finale-confetti", View: playerShot("finale", 24, nil)},
		tuishots.State{Name: "finale-copied", View: playerShot("finale", settled, func(p *Player) { p.copiedUntil = p.clock + 1 })},
		tuishots.State{Name: "paused", View: playerShot("streak", settled, func(p *Player) { p.paused = true })},
		tuishots.State{Name: "waiting", View: func(width, height int) string {
			p := NewPlayer(nil, 2026)
			p.SetSize(width, height)
			p.clock = 13
			return p.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "greeting-gathering", View: func(width, height int) string {
			state := fixtureWrapped()
			state.Status, state.Report, state.Kaomoji = daemon.WrappedComputing, nil, nil
			state.Progress = &daemon.WrappedProgress{Phase: daemon.ProgressGathering, Done: 7_940, Total: 12_600}
			p := GreetingFor(nil, state, nil)
			p.SetSize(width, height)
			p.clock = 13
			return p.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "greeting-counting", View: func(width, height int) string {
			state := fixtureWrapped()
			state.Status, state.Report, state.Kaomoji = daemon.WrappedComputing, nil, nil
			state.Progress = &daemon.WrappedProgress{Phase: daemon.ProgressCounting, Done: 41_200, Total: 160_000}
			p := GreetingFor(nil, state, nil)
			p.SetSize(width, height)
			p.clock = 30
			return p.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "failed", View: func(width, height int) string {
			p := NewPlayer(nil, 2026)
			p.SetSize(width, height)
			state := fixtureWrapped()
			state.Status, state.Report = daemon.WrappedFailed, nil
			state.Failure = &protocol.SafeReason{Code: "stats_failed", Detail: "the kaomoji count stopped at an unreadable message"}
			p, _ = p.Update(wrappedLoadedMsg{Gen: p.Generation, State: state})
			return p.ViewWithFooter(chrome.FooterLine)
		}},
		tuishots.State{Name: "a-quiet-year", View: func(width, height int) string {
			state := fixtureWrapped()
			state.Report.Totals = daemon.StatsTotals{}
			p := PlayerFor(nil, state)
			p.SetSize(width, height)
			p.frame = settled
			return p.ViewWithFooter(chrome.FooterLine)
		}},
	)
	tuishots.Register("wrapped", states...)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
