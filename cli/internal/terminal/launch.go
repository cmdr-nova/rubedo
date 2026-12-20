package terminal

import (
	"context"
	"io"
	"os"
	"strconv"
	"sync"
	"time"

	"albedo/cli/internal/localdaemon"

	"github.com/charmbracelet/x/ansi"
	"github.com/charmbracelet/x/term"
)

// launchLineDelay is how long a launch runs before its line shows, so
// attaching to a daemon already up draws nothing; launchFrameEvery is how
// often the line redraws.
const (
	launchLineDelay  = 300 * time.Millisecond
	launchFrameEvery = 150 * time.Millisecond
)

// launchStars twinkle at the start of the line while albedo starts.
var launchStars = []string{"✦", "✧", "⋆", "✧"}

// launchText is the launch line frame frames in, width cells wide at most:
// what albedo is doing, then what the daemon's log last said.
func launchText(verb string, status localdaemon.StartupStatus, frame, width int) string {
	line := launchStars[frame%len(launchStars)] + " " + verb + " albedo"
	detail := ""
	switch {
	case status.Phase != "":
		detail = status.Phase
	case status.Compiled > 0:
		detail = "recompiling gleam · " + status.Compiling + " (" + strconv.Itoa(status.Compiled) + ")"
	}
	if detail != "" {
		line += ansi.SGR(ansi.AttrFaint) + " · " + detail + ansi.SGR(ansi.AttrNormalIntensity)
	}
	return ansi.Truncate(line, max(1, width), "…")
}

// launchLine draws the launch line on a terminal and clears it before
// anything else is written there.
type launchLine struct {
	out    io.Writer
	width  func() int
	stop   chan struct{}
	done   chan struct{}
	verb   string
	status localdaemon.StartupStatus
	mu     sync.Mutex
	frame  int
	shown  bool
}

// ShowLaunch shows one status line on stderr while a daemon starts under the
// returned context: verb, as in "starting", and what the daemon logs. done
// clears it. Anything written to t.Err meanwhile clears the line first. A
// stderr that is not a terminal shows nothing.
func (t *Service) ShowLaunch(ctx context.Context, verb string) (context.Context, func()) {
	file, ok := t.Err.(*os.File)
	if !ok || !term.IsTerminal(file.Fd()) {
		return ctx, func() {}
	}
	line := startLaunchLine(file, verb, func() int {
		width, _, err := term.GetSize(file.Fd())
		if err != nil || width <= 0 {
			return 80
		}
		return width
	})
	t.Err = line
	return localdaemon.WithStartupStatus(ctx, line.report), func() {
		line.close()
		t.Err = file
	}
}

// startLaunchLine starts drawing the line on out, width cells wide.
func startLaunchLine(out io.Writer, verb string, width func() int) *launchLine {
	line := &launchLine{out: out, verb: verb, width: width, stop: make(chan struct{}), done: make(chan struct{})}
	go line.run()
	return line
}

func (l *launchLine) report(status localdaemon.StartupStatus) {
	l.mu.Lock()
	l.status = status
	l.mu.Unlock()
}

// close stops drawing and clears the line.
func (l *launchLine) close() {
	close(l.stop)
	<-l.done
	l.mu.Lock()
	l.clear()
	l.mu.Unlock()
}

func (l *launchLine) run() {
	defer close(l.done)
	select {
	case <-l.stop:
		return
	case <-time.After(launchLineDelay):
	}
	ticker := time.NewTicker(launchFrameEvery)
	defer ticker.Stop()
	for {
		l.mu.Lock()
		// One cell short of the width, so the cursor never wraps the line.
		_, _ = io.WriteString(l.out, "\r"+launchText(l.verb, l.status, l.frame, l.width()-1)+ansi.EraseLineRight)
		l.frame++
		l.shown = true
		l.mu.Unlock()
		select {
		case <-l.stop:
			return
		case <-ticker.C:
		}
	}
}

// clear erases the line, if it is on screen; the caller holds mu.
func (l *launchLine) clear() {
	if l.shown {
		_, _ = io.WriteString(l.out, "\r"+ansi.EraseLineRight)
		l.shown = false
	}
}

// Write clears the line and writes p under it; the next frame draws the line
// again.
func (l *launchLine) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.clear()
	return l.out.Write(p)
}
