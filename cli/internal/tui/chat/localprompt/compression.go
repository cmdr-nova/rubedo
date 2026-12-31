package localprompt

import (
	"context"
	"fmt"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Compression asks whether to compress the transcripts a daemon saved before
// it compressed them, and shows how far that got. One is shared by every chat
// of a workspace, so an answer or "later" holds when another session opens.
type Compression struct {
	conn     *daemon.Connection
	state    daemon.HistoryCompression
	tick     func(time.Duration, func(time.Time) tea.Msg) tea.Cmd
	revision int
	unready  int
	later    bool
	// watched is whether this client saw a run going on, so only it tells of
	// the end.
	watched bool
}

// CompressionMsg is a reading, a choice's answer, or the time for a reading.
type CompressionMsg struct {
	state    *daemon.HistoryCompression
	err      error
	revision int
	chose    bool
}

// CompressionRead is a first reading of state.
func CompressionRead(state daemon.HistoryCompression) CompressionMsg {
	return CompressionMsg{state: &state}
}

// CompressionNews is what an update has to tell once, outside the rows.
type CompressionNews struct {
	Notice string
	Error  string
}

const (
	compressionPoll = 2 * time.Second
	// A daemon that just started may still be measuring what it holds, and
	// says there is nothing until then.
	unreadyPoll  = 10 * time.Second
	unreadyPolls = 6
)

func NewCompression(conn *daemon.Connection, tick func(time.Duration, func(time.Time) tea.Msg) tea.Cmd) *Compression {
	return &Compression{conn: conn, tick: tick}
}

// Start reads the state. A daemon that never asks answers nothing.
func (c *Compression) Start() tea.Cmd {
	if !daemon.HistoryCompressionSupported(c.conn) {
		return nil
	}
	return c.read()
}

func (c *Compression) read() tea.Cmd {
	c.revision++
	conn, revision := c.conn, c.revision
	return func() tea.Msg {
		state, err := daemon.GetHistoryCompression(context.Background(), conn)
		return CompressionMsg{state: &state, err: err, revision: revision}
	}
}

func (c *Compression) choose(compress bool) tea.Cmd {
	c.revision++
	conn, revision := c.conn, c.revision
	c.later = true
	return func() tea.Msg {
		state, err := daemon.ChooseHistoryCompression(context.Background(), conn, compress)
		return CompressionMsg{state: &state, err: err, revision: revision, chose: true}
	}
}

func (c *Compression) after(wait time.Duration) tea.Cmd {
	revision := c.revision
	return c.tick(wait, func(time.Time) tea.Msg { return CompressionMsg{revision: revision} })
}

func (c *Compression) Update(msg CompressionMsg) (CompressionNews, tea.Cmd) {
	switch {
	case msg.revision != c.revision:
		return CompressionNews{}, nil
	case msg.state == nil:
		return CompressionNews{}, c.read()
	case msg.err != nil && msg.chose:
		c.later = false
		return CompressionNews{Error: "your answer about old transcripts was not saved: " + msg.err.Error()}, nil
	case msg.err != nil:
		return CompressionNews{}, c.wait()
	}
	before := c.state
	c.state = *msg.state
	switch c.state.Status {
	case daemon.HistoryRunning:
		c.watched = true
		return CompressionNews{}, c.after(compressionPoll)
	case daemon.HistoryNone:
		return CompressionNews{}, c.wait()
	case daemon.HistoryFailed:
		if before.Status != daemon.HistoryFailed {
			// A new failure is asked about even after an answer.
			c.later = false
		}
	case daemon.HistoryKept:
		if msg.chose {
			return CompressionNews{Notice: "old transcripts stay as they are · albedo storage compress does it later"}, nil
		}
	case daemon.HistoryFinished:
		if c.watched {
			c.watched = false
			return CompressionNews{Notice: "old transcripts compressed · " + CompressionSaved(c.state.SavedBytes)}, nil
		}
	}
	return CompressionNews{}, nil
}

// CompressionSaved says what a run saved. The file keeps its size until it is
// shrunk.
func CompressionSaved(bytes int64) string {
	return chrome.ByteSize(bytes) + " smaller. To shrink the database file too, stop albedo and run albedo storage prune --vacuum."
}

// wait reads again a few times, more slowly while a run is going on than when
// it answers.
func (c *Compression) wait() tea.Cmd {
	if c.state.Status == daemon.HistoryRunning {
		return c.after(unreadyPoll)
	}
	c.unready++
	if c.unready >= unreadyPolls {
		return nil
	}
	return c.after(unreadyPoll)
}

// Pending reports whether the question is open.
func (c *Compression) Pending() bool {
	if c == nil || c.later {
		return false
	}
	return c.state.Status == daemon.HistoryUndecided || c.state.Status == daemon.HistoryFailed
}

// Answer handles a key while the question is open over an empty composer, as
// the .envrc question does: other typing is held back, so the first letter of
// a prompt never answers by accident.
func (c *Compression) Answer(msg tea.KeyPressMsg) (tea.Cmd, bool) {
	switch {
	case strings.EqualFold(msg.Text, "y"):
		return c.choose(true), true
	case strings.EqualFold(msg.Text, "n"):
		return c.choose(false), true
	case msg.String() == "esc":
		c.later = true
		return nil, true
	case msg.Text != "":
		return nil, true
	}
	return nil, false
}

// Rows is the question or the progress above the composer: one row, or the
// words over the keys when they do not fit beside each other.
func (c *Compression) Rows(width int) []string {
	if c == nil {
		return nil
	}
	size := chrome.ByteSize(c.state.OldBytes)
	if c.state.Status == daemon.HistoryRunning {
		row := fmt.Sprintf("compressing %s of old transcripts · %d%%", size, c.state.Percent)
		return []string{chrome.DefaultStyles.Muted.Render(ansi.Truncate(row, width, "…"))}
	}
	if !c.Pending() {
		return nil
	}
	question, does := "Compress "+size+" of old transcripts? It runs in the background.", "compress"
	if c.state.Status == daemon.HistoryFailed {
		question, does = fmt.Sprintf("Compressing old transcripts stopped at %d%%", c.state.Percent), "try again"
		if c.state.Failure != nil {
			question += ": " + chrome.SingleLine(c.state.Failure.Detail)
		}
	}
	keys := chrome.KeyHints(chrome.Hint{Key: "y", Does: does}, chrome.Hint{Key: "n", Does: "keep them as they are"}, chrome.Hint{Key: "esc", Does: "later"})
	var rows []string
	for line := range strings.SplitSeq(ansi.Wrap(question, max(1, width), ""), "\n") {
		rows = append(rows, chrome.DefaultStyles.Warning.Render(line))
	}
	if len(rows) == 1 && ansi.StringWidth(rows[0])+3+ansi.StringWidth(keys) <= width {
		return []string{rows[0] + "   " + keys}
	}
	return append(rows, ansi.Truncate(keys, width, "…"))
}
