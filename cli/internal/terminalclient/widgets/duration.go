package widgets

import (
	"fmt"
	"time"
)

// DurationSpan formats an elapsed duration as a compact terminal label.
func DurationSpan(d time.Duration) string {
	d = max(d, 0)
	units := func(big, small time.Duration, bigName, smallName string) string {
		out := fmt.Sprintf("%d%s", d/big, bigName)
		if rest := (d % big) / small; rest > 0 {
			out += fmt.Sprintf("%d%s", rest, smallName)
		}
		return out
	}
	switch {
	case d < time.Minute:
		return "<1m"
	case d < time.Hour:
		return fmt.Sprintf("%dm", d/time.Minute)
	case d < 24*time.Hour:
		return units(time.Hour, time.Minute, "h", "m")
	}
	return units(24*time.Hour, time.Hour, "d", "h")
}
