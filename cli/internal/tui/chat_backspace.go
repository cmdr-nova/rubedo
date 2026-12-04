package tui

import "time"

const (
	// holdGap is the longest pause between two repeats of a held key. Tapping
	// is slower than any key repeat rate a terminal sends.
	holdGap = 110 * time.Millisecond
	// holdChars is how long a hold deletes characters before it takes words.
	holdChars = 600 * time.Millisecond
	// holdWordPace is the least time between two words, whatever the repeat rate.
	holdWordPace = 80 * time.Millisecond
)

type backspaceStep int

const (
	deleteChar backspaceStep = iota
	deleteWord
	deleteNothing
)

// heldBackspace tells a held backspace from tapping by the rhythm of its
// repeats, so a long hold moves on from characters to words. A terminal
// reports a repeat as one more key press.
type heldBackspace struct {
	since, last, word time.Time
}

// press returns what the backspace arriving at now deletes.
func (h *heldBackspace) press(now time.Time) backspaceStep {
	if now.Sub(h.last) > holdGap {
		h.since = now
	}
	h.last = now
	switch {
	case now.Sub(h.since) < holdChars:
		return deleteChar
	case now.Sub(h.word) < holdWordPace:
		return deleteNothing
	}
	h.word = now
	return deleteWord
}
