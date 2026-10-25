package tui

import (
	"time"

	tea "charm.land/bubbletea/v2"
)

// TickFunc schedules a message after a duration.
type TickFunc func(time.Duration, func(time.Time) tea.Msg) tea.Cmd

func useTick(tick TickFunc, d time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
	if tick == nil {
		return tea.Tick(d, fn)
	}
	return tick(d, fn)
}
