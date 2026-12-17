// Package presentation formats session metadata for terminal displays.
package presentation

import (
	"fmt"
	"regexp"
	"time"
)

var sanitizerRegex = regexp.MustCompile(`[\p{Cc}\x{202a}-\x{202e}\x{2066}-\x{2069}]`)

// SessionText replaces control characters and direction overrides in session metadata.
func SessionText(text string) string { return sanitizerRegex.ReplaceAllString(text, " ") }

func AssistantAge(timestamp *int64, now time.Time) string {
	if timestamp == nil {
		return "time unknown"
	}
	elapsedSeconds := max(0, now.Unix()-*timestamp)
	if elapsedSeconds < 60 {
		return "just now"
	}
	if elapsedSeconds < 3600 {
		return fmt.Sprintf("%dm ago", elapsedSeconds/60)
	}
	if elapsedSeconds < 86400 {
		return fmt.Sprintf("%dh ago", elapsedSeconds/3600)
	}
	return fmt.Sprintf("%dd ago", elapsedSeconds/86400)
}

// CompactAge formats an age for a narrow session or workspace list.
func CompactAge(ts *int64, now time.Time) string {
	if ts == nil {
		return "—"
	}
	d := now.Sub(time.Unix(*ts, 0))
	switch {
	case d < time.Minute:
		return "now"
	case d < time.Hour:
		return fmt.Sprintf("%dm", int(d.Minutes()))
	case d < 24*time.Hour:
		return fmt.Sprintf("%dh", int(d.Hours()))
	case d < 14*24*time.Hour:
		return fmt.Sprintf("%dd", int(d.Hours()/24))
	case d < 60*24*time.Hour:
		return fmt.Sprintf("%dw", int(d.Hours()/24/7))
	}
	return fmt.Sprintf("%dmo", int(d.Hours()/24/30))
}

// HashSeed starts an FNV-1a hash used for stable presentation choices.
const HashSeed uint64 = 14695981039346656037

// HashString extends a seeded FNV-1a hash with text.
func HashString(h uint64, s string) uint64 {
	for i := range len(s) {
		h ^= uint64(s[i])
		h *= 1099511628211
	}
	return h
}
