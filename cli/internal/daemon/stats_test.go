package daemon

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

// statsFake serves the stats routes from the contract fixtures, records what
// was asked, and checks every exchange against the contract.
func statsFake(t *testing.T) (*Connection, func() []string) {
	t.Helper()
	var mu sync.Mutex
	var asked []string
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write(testwire.ServerWith("stats"))
			return
		}
		mu.Lock()
		asked = append(asked, r.Method+" "+r.URL.RequestURI())
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/stats":
			_, _ = w.Write(testwire.StatsReport)
		case r.URL.Path == "/wrapped":
			_, _ = w.Write(testwire.WrappedState)
		case strings.HasSuffix(r.URL.Path, "/seen"):
			w.WriteHeader(http.StatusNoContent)
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
		}
	}))
	return attachFake(t, server), func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), asked...)
	}
}

func TestStatsOperationsAskForTheYearOnTheClientsClock(t *testing.T) {
	conn, asked := statsFake(t)
	if !StatsSupported(conn) {
		t.Fatal("a daemon advertising stats reads as one without")
	}
	year, err := GetStats(t.Context(), conn, 2026, -300)
	if err != nil {
		t.Fatal(err)
	}
	if year.Year == nil || *year.Year != 2026 || year.Totals.TypedMessages != 7207 || len(year.Hours) != 24 || len(year.Punchcard) != 7 {
		t.Fatalf("the report was not read whole: year %v, totals %+v", year.Year, year.Totals)
	}
	if _, err = GetStats(t.Context(), conn, 0, 2000); err != nil {
		t.Fatal(err)
	}
	state, err := GetWrapped(t.Context(), conn, 2026, -300)
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != WrappedReady || !state.Available || state.Seen || state.Report == nil || state.Kaomoji == nil {
		t.Fatalf("wrapped = %+v", state)
	}
	if err := MarkWrappedSeen(t.Context(), conn, 2026); err != nil {
		t.Fatal(err)
	}
	if err := ClearWrappedSeen(t.Context(), conn, 2026); err != nil {
		t.Fatal(err)
	}
	// All time sends no year, and an offset past what any clock runs is held
	// to the widest the daemon accepts.
	want := []string{
		"GET /stats?year=2026&utc_offset_minutes=-300",
		"GET /stats?utc_offset_minutes=840",
		"GET /wrapped?year=2026&utc_offset_minutes=-300",
		"PUT /wrapped/2026/seen",
		"DELETE /wrapped/2026/seen",
	}
	if got := asked(); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("asked\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// A report the screens could not draw is refused where it is read. The
// contract already bounds these, so this fake is a plain server: the checked
// one would refuse to send them.
func TestStatsReportsAScreenCannotDrawAreRefused(t *testing.T) {
	report := func(state map[string]any) map[string]any { return state["report"].(map[string]any) }
	for name, edit := range map[string]func(map[string]any){
		"an hour too many":       func(s map[string]any) { report(s)["hours"] = append(report(s)["hours"].([]any), 0) },
		"a day it cannot read":   func(s map[string]any) { report(s)["busiest_day"].(map[string]any)["date"] = "5 november" },
		"an unknown status":      func(s map[string]any) { s["status"] = "baking" },
		"a stamp it cannot read": func(s map[string]any) { report(s)["generated_at"] = "last tuesday" },
	} {
		t.Run(name, func(t *testing.T) {
			var state map[string]any
			if err := json.Unmarshal(testwire.WrappedState, &state); err != nil {
				t.Fatal(err)
			}
			edit(state)
			body, err := json.Marshal(state)
			if err != nil {
				t.Fatal(err)
			}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/server" {
					_, _ = w.Write(testwire.ServerWith("stats"))
					return
				}
				_, _ = w.Write(body)
			}))
			t.Cleanup(server.Close)
			_, err = GetWrapped(t.Context(), attachFake(t, server), 2026, 0)
			if _, ok := errors.AsType[*ProtocolError](err); !ok {
				t.Fatalf("read %v, want the answer refused", err)
			}
		})
	}
}
