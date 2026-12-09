package tui

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
)

var whitespaceRegex = regexp.MustCompile(`[\p{Cc}\p{Cf}\p{Z}]+`)

// previewText is a checkpoint's preview on one line, whole.
func previewText(value string) string {
	clean := strings.TrimSpace(whitespaceRegex.ReplaceAllString(value, " "))
	if clean == "" {
		return "(empty)"
	}
	return clean
}

// readablePreview is previewText cut short for a question.
func readablePreview(value string) string {
	runes := []rune(previewText(value))
	if len(runes) <= 96 {
		return string(runes)
	}
	return string(runes[:95]) + "…"
}

type TreeCancelMsg struct{}

type TreeRewindSuccessMsg struct {
	Outcome    daemon.RewindOutcome
	Generation int
}
type TreeRewindReloadMsg struct {
	Session    daemon.Session
	Err        error
	Outcome    daemon.RewindOutcome
	Generation int
}

type TreeForkSuccessMsg struct {
	Session    daemon.Session
	Generation int
}

type treeLoadedMsg struct {
	Err        error
	NextCursor *int
	Items      []daemon.TreeCheckpoint
	Gen        int
	HasMore    bool
}

type treeRewoundMsg struct {
	Err     error
	Outcome daemon.RewindOutcome
	Gen     int
}

type treeForkedMsg struct {
	Err     error
	Session daemon.Session
	Gen     int
}

// TreePickerModel lists a session's checkpoints. Enter asks, and a second
// enter branches the session from the checkpoint under the cursor.
type TreePickerModel struct {
	listView
	pageStatus

	NextCursor  *int
	Conn        *daemon.Connection
	SessionID   string
	ForkError   string
	confirm     chrome.Confirm
	Cursors     []int
	Checkpoints []daemon.TreeCheckpoint
	PageIndex   int
	HasMore     bool
	Forking     bool
	Rewinding   bool
	Summarizing bool
	ForkOnly    bool
}

func NewTreePickerModel(conn *daemon.Connection, sessionID string) TreePickerModel {
	return TreePickerModel{
		Conn:       conn,
		SessionID:  sessionID,
		Cursors:    []int{0},
		pageStatus: newPageStatus(true),
		listView:   newListView("find a checkpoint"),
	}
}

// NewForkPickerModel lists the same checkpoints, but only forks from them.
func NewForkPickerModel(conn *daemon.Connection, sessionID string) TreePickerModel {
	m := NewTreePickerModel(conn, sessionID)
	m.ForkOnly = true
	return m
}

func (m *TreePickerModel) SetSize(width, height int) {
	m.pageStatus.SetSize(width, height)
	m.setSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *TreePickerModel) Confirming() bool { return m.confirm.Asking() }

func (m *TreePickerModel) Init() tea.Cmd {
	return m.loadTreeCmd(0, m.Generation)
}

func (m *TreePickerModel) loadPage(after int) (TreePickerModel, tea.Cmd) {
	m.Loading, m.Error = true, ""
	m.Generation = nextPageGeneration()
	return *m, m.loadTreeCmd(after, m.Generation)
}

func (m *TreePickerModel) loadTreeCmd(after, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}

		resp, err := daemon.GetSessionTree(context.Background(), conn, sessionID, after, 50)
		if err != nil {
			return treeLoadedMsg{Err: err, Gen: gen}
		}
		return treeLoadedMsg{
			Items:      resp.Items,
			NextCursor: resp.NextCursor,
			HasMore:    resp.HasMore,
			Gen:        gen,
		}
	}
}

func (m *TreePickerModel) rewindCmd(checkpointID string, summarize bool, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeRewoundMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		outcome, err := daemon.RewindSession(context.Background(), conn, sessionID, checkpointID, summarize)
		return treeRewoundMsg{Outcome: outcome, Err: err, Gen: gen}
	}
}

func (m *TreePickerModel) forkCmd(checkpointID string, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeForkedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		branch, err := daemon.ForkSession(context.Background(), conn, sessionID, daemon.ForkRequest{Checkpoint: checkpointID})
		return treeForkedMsg{Session: branch, Err: err, Gen: gen}
	}
}

// current is the checkpoint under the cursor.
func (m *TreePickerModel) current() (daemon.TreeCheckpoint, bool) {
	row, ok := m.highlighted()
	if !ok {
		return daemon.TreeCheckpoint{}, false
	}
	i := slices.IndexFunc(m.Checkpoints, func(cp daemon.TreeCheckpoint) bool { return cp.ID == row.key })
	if i < 0 {
		return daemon.TreeCheckpoint{}, false
	}
	return m.Checkpoints[i], true
}

func (m *TreePickerModel) setCheckpoints(items []daemon.TreeCheckpoint) {
	m.Checkpoints = items
	rows := make([]listEntry, len(items))
	for i, cp := range items {
		rows[i] = listEntry{
			key:    cp.ID,
			lead:   chrome.DefaultStyles.Faint.Render(cp.Type),
			name:   previewText(cp.Preview),
			search: []string{cp.Type},
			detail: func(width int) []string { return checkpointDetails(cp, width, m.ForkOnly) },
		}
	}
	m.setRows(rows)
}

// checkpointDetails is the pane: the checkpoint's type and whole preview,
// and what rewinding or branching from it does.
func checkpointDetails(cp daemon.TreeCheckpoint, width int, forkOnly bool) []string {
	lines := paneTitle(previewText(cp.Preview), "", width)
	lines = append(lines, factRows("type", cp.Type, width)...)
	lines = append(lines, "")
	if forkOnly {
		return append(lines, paneNote("This creates a new session with a fresh Python namespace. Workspace files stay unchanged.", width)...)
	}
	return append(lines, paneNote("Everything from this message on moves to an archived session, and the message returns to the composer. Workspace files and the Python namespace are not rewound.", width)...)
}

// fork branches the session from the checkpoint the question named.
func (m *TreePickerModel) fork() tea.Cmd {
	cp, ok := m.current()
	if !ok || cp.ID != m.confirm.Target {
		m.confirm.Dismiss()
		return nil
	}
	m.Forking, m.ForkError, m.Error = true, "", ""
	m.Generation = nextPageGeneration()
	return m.forkCmd(cp.ID, m.Generation)
}

func (m *TreePickerModel) rewind(summarize bool) tea.Cmd {
	cp, ok := m.current()
	if !ok || cp.ID != m.confirm.Target {
		m.confirm.Dismiss()
		return nil
	}
	m.Rewinding, m.Summarizing = true, summarize
	m.Generation = nextPageGeneration()
	return m.rewindCmd(cp.ID, summarize, m.Generation)
}

func (m *TreePickerModel) Update(msg tea.Msg) (TreePickerModel, tea.Cmd) {
	switch msg := msg.(type) {
	case treeLoadedMsg:
		if !m.settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.setCheckpoints(msg.Items)
		m.NextCursor, m.HasMore = msg.NextCursor, msg.HasMore
		m.confirm.Dismiss()
		m.ForkError, m.Error = "", ""
		return *m, nil

	case treeRewoundMsg:
		if msg.Gen != m.Generation {
			return *m, nil
		}
		m.Rewinding, m.Summarizing = false, false
		if msg.Err != nil {
			m.ForkError = chrome.OperationError(msg.Err, "", "Rewind failed; try again.")
			return *m, nil
		}
		return *m, func() tea.Msg { return TreeRewindSuccessMsg{Outcome: msg.Outcome, Generation: msg.Gen} }

	case treeForkedMsg:
		if msg.Gen != m.Generation {
			return *m, nil
		}
		m.Forking = false
		if msg.Err != nil {
			// The question stays open, so enter retries.
			m.ForkError = chrome.OperationError(msg.Err, "", "Branch may have been created; check the session list before branching again.")
			return *m, nil
		}
		return *m, func() tea.Msg { return TreeForkSuccessMsg{Session: msg.Session, Generation: msg.Gen} }

	case tea.KeyPressMsg:
		return m.key(msg)
	}
	cmd := m.update(msg)
	return *m, cmd
}

func (m *TreePickerModel) key(msg tea.KeyPressMsg) (TreePickerModel, tea.Cmd) {
	key := msg.String()
	switch {
	case m.confirm.Asking() && !m.Forking && !m.Rewinding:
		return m.confirmKey(msg)
	case key == "esc" || key == "ctrl+c" || key == "ctrl+d":
		return *m, func() tea.Msg { return TreeCancelMsg{} }
	case m.Forking || m.Rewinding || m.Loading:
		return *m, nil
	}
	return m.browseKey(msg)
}

func (m *TreePickerModel) browseKey(msg tea.KeyPressMsg) (TreePickerModel, tea.Cmd) {
	switch key := msg.String(); key {
	case "enter", "ctrl+s", "ctrl+g":
		m.askCheckpointAction(key)
		return *m, nil
	case "ctrl+r":
		return m.loadPage(m.Cursors[m.PageIndex])
	case "pgdown":
		// Past the last row, paging moves on to the next server page.
		if m.HasMore && m.NextCursor != nil && m.Cursor >= len(m.shown)-1 {
			next := *m.NextCursor
			m.Cursors = append(m.Cursors[:m.PageIndex+1], next)
			m.PageIndex++
			return m.loadPage(next)
		}
	case "pgup":
		if m.PageIndex > 0 && m.Cursor == 0 {
			m.PageIndex--
			return m.loadPage(m.Cursors[m.PageIndex])
		}
	}
	cmd := m.update(msg)
	return *m, cmd
}

func (m *TreePickerModel) confirmKey(msg tea.KeyPressMsg) (TreePickerModel, tea.Cmd) {
	if m.confirm.Key(msg) {
		if m.confirm.What == "branch" {
			return *m, m.fork()
		}
		return *m, m.rewind(m.confirm.What == "summary")
	}
	if !m.confirm.Asking() {
		m.ForkError = ""
	}
	return *m, nil
}

func (m *TreePickerModel) askCheckpointAction(key string) {
	cp, ok := m.current()
	if !ok || (key != "enter" && m.ForkOnly) {
		return
	}
	m.ForkError = ""
	switch {
	case key == "ctrl+g" || m.ForkOnly:
		m.confirm.Ask("branch", cp.ID, "branch", fmt.Sprintf("Branch after %s · %s?", cp.Type, readablePreview(cp.Preview)))
	case key == "ctrl+s":
		m.confirm.Ask("summary", cp.ID, "summary", fmt.Sprintf("Rewind to before %q and summarize what you leave?", readablePreview(cp.Preview)))
	default:
		m.confirm.Ask("rewind", cp.ID, "rewind", fmt.Sprintf("Rewind to before %q? Everything after it moves to an archived session.", readablePreview(cp.Preview)))
	}
}

func (m *TreePickerModel) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() && !m.Forking && !m.Rewinding {
		return m.confirm.RenderFooter(render, width, m.ForkError)
	}
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "rewind"}, {Key: "ctrl+s", Does: "rewind + summarize"}, {Key: "ctrl+g", Does: "fork"}, {Key: "esc", Does: "back"}, {Key: chrome.PageKeys, Does: "page"}, {Key: "ctrl+r", Does: "refresh"}}
	if m.ForkOnly {
		hints = []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "branch"}, {Key: "esc", Does: "back"}, {Key: chrome.PageKeys, Does: "page"}, {Key: "ctrl+r", Does: "refresh"}}
	}
	if m.Error != "" {
		hints = []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	}
	var status string
	urgent := true
	switch {
	case m.Forking:
		status = chrome.DefaultStyles.Busy.Render("forking…")
	case m.Rewinding:
		if m.Summarizing {
			status = chrome.DefaultStyles.Busy.Render("summarizing…")
		} else {
			status = chrome.DefaultStyles.Busy.Render("rewinding…")
		}
	case m.Loading:
		status, urgent = chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(m.Error)
	}
	return render(width, hints, status, urgent)
}

func (m *TreePickerModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *TreePickerModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	lv := m.listView
	command, subtitle, summary := "/tree", "rewind history", "everything from this message on moves to an archived session"
	lv.Empty = "no checkpoints to rewind to"
	if m.ForkOnly {
		command, subtitle, summary = "/fork", "branch history", "this creates a new session with a fresh Python namespace"
		lv.Empty = "no checkpoints to branch from"
	}
	switch {
	case m.Loading:
		lv.Empty = "loading history…"
	case m.Error != "":
		lv.Empty = "could not load history"
	}
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render(command)
	f := lv.frame(title, chrome.DefaultStyles.Faint.Render(subtitle), m.footer(render, max(1, m.Width)))
	// Without the pane's room, the note still reads as one line.
	if m.Error == "" {
		f.Summary = summary
	}
	return f
}

func (m *TreePickerModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
