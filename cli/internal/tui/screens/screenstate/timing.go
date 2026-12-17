package screenstate

import (
	"time"

	tea "charm.land/bubbletea/v2"
)

// TickFunc schedules a message after a duration.
type TickFunc func(time.Duration, func(time.Time) tea.Msg) tea.Cmd

// After schedules a message, using the default timer when no scheduler was supplied.
func After(tick TickFunc, d time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
	if tick == nil {
		return tea.Tick(d, fn)
	}
	return tick(d, fn)
}

// PreviewDebounce avoids a request on every cursor movement.
const PreviewDebounce = 120 * time.Millisecond
