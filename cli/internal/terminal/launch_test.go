package terminal

import (
	"bytes"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/testutil/tuishots"

	"github.com/charmbracelet/x/ansi"
)

// The launch line says what albedo does, then what the daemon last logged:
// the package Gleam compiles with how many it has, or a startup phase, cut to
// the terminal's width.
func TestLaunchTextSaysWhatTheDaemonIsDoing(t *testing.T) {
	compiling := localdaemon.StartupStatus{Compiling: "albedo_ext_web_search", Compiled: 63}
	for _, c := range []struct {
		status localdaemon.StartupStatus
		verb   string
		want   string
		width  int
	}{
		{verb: "starting", width: 80, want: "✦ starting albedo"},
		{status: compiling, verb: "starting", width: 80, want: "✦ starting albedo · recompiling gleam · albedo_ext_web_search (63)"},
		{status: localdaemon.StartupStatus{Compiled: 63, Phase: "opening storage"}, verb: "starting", width: 80, want: "✦ starting albedo · opening storage"},
		{status: localdaemon.StartupStatus{Phase: "stopping the running daemon"}, verb: "restarting", width: 80, want: "✦ restarting albedo · stopping the running daemon"},
		{status: compiling, verb: "starting", width: 30, want: "✦ starting albedo · recompili…"},
	} {
		if got := ansi.Strip(launchText(c.verb, c.status, 0, c.width)); got != c.want {
			t.Errorf("launch text at %d = %q, want %q", c.width, got, c.want)
		}
	}
}

// syncBuffer is a terminal the line draws on from its own goroutine.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// A launch that finishes before the delay draws nothing. A longer one redraws
// one line in place, clears it before another message is written under it,
// and leaves nothing behind once done.
func TestLaunchLineDrawsInPlaceAndClearsItself(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		quick := &syncBuffer{}
		startLaunchLine(quick, "starting", func() int { return 80 }).close()
		if quick.String() != "" {
			t.Fatalf("a launch shorter than the delay drew %q", quick.String())
		}

		out := &syncBuffer{}
		line := startLaunchLine(out, "starting", func() int { return 80 })
		time.Sleep(launchLineDelay)
		synctest.Wait()
		line.report(localdaemon.StartupStatus{Phase: "opening storage"})
		time.Sleep(launchFrameEvery)
		synctest.Wait()
		if _, err := line.Write([]byte("daemon service: registering it again\n")); err != nil {
			t.Fatal(err)
		}
		line.close()
		want := "\r✦ starting albedo\x1b[K" +
			"\r✧ starting albedo · opening storage\x1b[K" +
			"\r\x1b[Kdaemon service: registering it again\n"
		if got := ansi.Strip(out.String()); got != ansi.Strip(want) || !strings.HasSuffix(out.String(), want[strings.LastIndex(want, "\r"):]) {
			t.Fatalf("drew %q, want %q", out.String(), want)
		}
	})
}

// launchShot is the terminal while albedo starts: a shell prompt, then the
// launch line under it, one cell short of the width as it is drawn.
func launchShot(verb string, status localdaemon.StartupStatus, frame int) func(width, height int) string {
	return func(width, height int) string {
		rows := make([]string, height)
		rows[0] = "~/Developer/albedo $ albedo"
		rows[1] = launchText(verb, status, frame, width-1)
		return strings.Join(rows, "\n")
	}
}

func init() {
	compiling := localdaemon.StartupStatus{Compiling: "albedo_ext_web_search", Compiled: 63}
	tuishots.Register("launch",
		tuishots.State{Name: "waiting", View: launchShot("starting", localdaemon.StartupStatus{}, 0)},
		tuishots.State{Name: "recompiling", View: launchShot("starting", compiling, 1)},
		tuishots.State{Name: "opening-storage", View: launchShot("starting", localdaemon.StartupStatus{Compiled: 63, Phase: "opening storage"}, 2)},
		tuishots.State{Name: "restarting", View: launchShot("restarting", localdaemon.StartupStatus{Phase: "stopping the running daemon"}, 3)},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
