// Package screenstate owns request generations and status for TUI screens.
package screenstate

import "sync/atomic"

// PageStatus is the state every screen shares: the terminal size, the load
// or save in flight, and the last error and notice. Every request carries
// the Generation it was started under; a reply under any other is stale.
type PageStatus struct {
	Error, Notice             string
	Width, Height, Generation int
	Loading, Saving           bool
}

// NewPageStatus starts a screen's first request under a new generation.
func NewPageStatus(loading bool) PageStatus {
	return PageStatus{Loading: loading, Generation: NextGeneration()}
}

// Commands outlive closed screens; unique generations reject their replies.
var pageGeneration atomic.Int64

func NextGeneration() int { return int(pageGeneration.Add(1)) }

func (p *PageStatus) SetSize(width, height int) { p.Width, p.Height = width, height }

// Settle takes a reply for the request busy tracks: false when it is stale
// or failed, with the failure shown.
func (p *PageStatus) Settle(gen int, err error, busy *bool) bool {
	if gen != p.Generation {
		return false
	}
	*busy = false
	if err != nil {
		p.Error = err.Error()
		return false
	}
	return true
}
