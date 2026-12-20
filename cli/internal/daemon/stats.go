package daemon

import (
	"context"
	"errors"
	"io"
	"net/http"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

// The stats report as the daemon sends it: facts only, which each screen puts
// in its own words.
type (
	StatsReport         = protocol.StatsReport
	StatsTotals         = protocol.StatsTotals
	StatsDay            = protocol.StatsDay
	StatsModel          = protocol.StatsModel
	StatsWorkspace      = protocol.StatsWorkspace
	StatsTool           = protocol.StatsTool
	StatsSession        = protocol.StatsSession
	StatsExtensionFact  = protocol.StatsExtensionFact
	WrappedState        = protocol.WrappedState
	WrappedKaomoji      = protocol.WrappedKaomoji
	WrappedKaomojiTally = protocol.WrappedKaomojiTally
)

// The states a year's wrapped can be in.
const (
	WrappedReady     = "ready"
	WrappedComputing = "computing"
	WrappedFailed    = "failed"
)

// StatsDateLayout is how a StatsDay names its day.
const StatsDateLayout = time.DateOnly

// StatsSupported reports whether the attached daemon keeps stats and wrapped.
// A daemon without them has neither screen, which is not an error.
func StatsSupported(conn *Connection) bool {
	return conn != nil && conn.binding().capability("stats") >= 1
}

// GetStats reads what the daemon remembers for one calendar year of the
// client's clock, or for all time when year is zero. offset is how far ahead
// of UTC that clock runs, in minutes.
func GetStats(ctx context.Context, conn *Connection, year, offset int) (StatsReport, error) {
	params := protocol.GetStatsParams{UtcOffsetMinutes: new(clampOffset(offset))}
	if year != 0 {
		params.Year = new(int64(year))
	}
	var report StatsReport
	err := executeRead(ctx, conn, operation{Capability: "stats", Name: "read stats", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetStatsRequest(base, &params)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &report); err != nil {
			return err
		}
		return checkStatsReport(report)
	})
	return report, err
}

// GetWrapped reads a year's wrapped and whether it was shown. A first read, or
// one under another offset, starts the daemon counting and answers computing;
// the caller reads again until it is ready.
func GetWrapped(ctx context.Context, conn *Connection, year, offset int) (WrappedState, error) {
	params := protocol.GetWrappedParams{Year: new(int64(year)), UtcOffsetMinutes: new(clampOffset(offset))}
	var state WrappedState
	err := executeRead(ctx, conn, operation{Capability: "stats", Name: "read wrapped", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetWrappedRequest(base, &params)
	}, Policy: readRecovery}, func(data []byte) error {
		if err := decodeRequired(data, &state); err != nil {
			return err
		}
		return checkWrappedState(state)
	})
	return state, err
}

// MarkWrappedSeen records that a year's wrapped was shown, so no client offers
// it unprompted again. Repeating it changes nothing.
func MarkWrappedSeen(ctx context.Context, conn *Connection, year int) error {
	return executeMutation(ctx, conn, operation{Capability: "stats", Name: "mark wrapped seen", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewMarkWrappedSeenRequest(base, int64(year))
	}, Policy: authRecovery}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

// ClearWrappedSeen forgets that a year's wrapped was shown, so it is offered
// again. Repeating it changes nothing.
func ClearWrappedSeen(ctx context.Context, conn *Connection, year int) error {
	return executeMutation(ctx, conn, operation{Capability: "stats", Name: "clear wrapped seen", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewClearWrappedSeenRequest(base, int64(year))
	}, Policy: authRecovery}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

func clampOffset(offset int) int64 {
	return int64(min(usageMaxOffsetMinutes, max(usageMinOffsetMinutes, offset)))
}

// checkStatsReport refuses a report a screen could not draw: an hour or a
// weekday missing, or a day or time it cannot read.
func checkStatsReport(r StatsReport) error {
	if len(r.Hours) != 24 {
		return fieldError("hours")
	}
	if len(r.Punchcard) != 7 {
		return fieldError("punchcard")
	}
	for _, day := range r.Punchcard {
		if len(day) != 24 {
			return fieldError("punchcard")
		}
	}
	if _, err := time.Parse(time.RFC3339, r.GeneratedAt); err != nil {
		return fmtField("generated_at", err)
	}
	if r.FirstActivityAt != nil {
		if _, err := time.Parse(time.RFC3339, *r.FirstActivityAt); err != nil {
			return fmtField("first_activity_at", err)
		}
	}
	dates := make([]string, 0, len(r.Days)+3)
	for _, day := range r.Days {
		dates = append(dates, day.Date)
	}
	if r.BusiestDay != nil {
		dates = append(dates, r.BusiestDay.Date)
	}
	if r.LongestStreak != nil {
		dates = append(dates, r.LongestStreak.Start, r.LongestStreak.End)
	}
	for _, date := range dates {
		if _, err := time.Parse(StatsDateLayout, date); err != nil {
			return fmtField("days", err)
		}
	}
	return nil
}

// checkWrappedState refuses a status this client does not know, and a report
// it could not draw.
func checkWrappedState(s WrappedState) error {
	switch s.Status {
	case WrappedReady, WrappedComputing, WrappedFailed:
	default:
		return fmtField("status", errors.New("unknown status "+s.Status))
	}
	if s.Report != nil {
		if err := checkStatsReport(*s.Report); err != nil {
			return fmtField("report", err)
		}
	}
	return nil
}
