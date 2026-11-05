package tui

import (
	"fmt"
	"strings"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// cdPhase is where the /cd question box is: asking while the preflight is
// out or answered, then moving, attaching or failed once yes was chosen. A
// move that reaches its checklist waits there until it is finished.
type cdPhase int

const (
	cdAsking cdPhase = iota
	cdMoving
	cdChecklist
	cdFinishing
	cdAttaching
	cdFailed
)

// The one question a /cd to another host's folder asks, worded as ana
// decided it.
const (
	cdQuestionText = "Copy memory and move the agent to this machine's daemon?"
	cdQuestionNote = "No runs only the model's python kernel remotely while its agent loop stays on this machine."
)

// cdQuestion is the box /cd opens over the screen for a folder on another
// host: yes moves the whole session to that host's daemon, no moves only
// its kernel there, as /cd always did. ↑↓ moves between the two, enter does
// the highlighted one, esc changes nothing.
type cdQuestion struct {
	retry      *WorkspaceRetry
	preflight  *daemon.TransferPreflight
	sessionID  string
	target     string
	transferID string
	// failure is why the move failed, or why the preflight could not say.
	failure string
	move    daemon.Move
	gen     int64
	frame   int
	phase   cdPhase
	// yes is the highlight; touched says a key moved it before the
	// preflight answered, so the answer leaves it where it is.
	yes, touched bool
	// hidden is a box put away with esc while the daemon goes on moving.
	hidden bool
	// later is the checklist's highlight on its second line.
	later bool
	// listed is a box on a move that reached its checklist, or reopened on
	// one: it shows the checklist, and a retry reads the move again rather
	// than starting it.
	listed bool
}

func newCDQuestion(sessionID, target string, retry *WorkspaceRetry) *cdQuestion {
	return &cdQuestion{sessionID: sessionID, target: target, retry: retry, gen: int64(nextPageGeneration())}
}

// host is the target's host as the session's place shows it.
func (q *cdQuestion) host() string {
	if q.preflight != nil && q.preflight.Host != "" {
		return q.preflight.Host
	}
	host, _ := daemon.SplitLocation(q.target)
	return host
}

func (q *cdQuestion) checking() bool { return q.preflight == nil && q.failure == "" }

// canMove says yes is a choice: the target's daemon answered and can take it.
func (q *cdQuestion) canMove() bool { return q.preflight != nil && q.preflight.Available }

// checked takes the preflight's answer. The highlight goes to yes when the
// move is possible, unless a key already moved it.
func (q *cdQuestion) checked(preflight daemon.TransferPreflight, err error) {
	if err != nil {
		q.failure = err.Error()
		q.yes = false
		return
	}
	q.preflight = &preflight
	q.yes = preflight.Available && (q.yes || !q.touched)
}

// cdChoice is what a key on the box asks for.
type cdChoice int

const (
	cdNothing cdChoice = iota
	cdClose
	cdHide
	cdChooseYes
	cdChooseNo
	cdFinish
	cdLater
)

// key settles a key press on a visible box. Every key is the box's: the
// ones it does not use are ignored, like a confirm.
func (q *cdQuestion) key(msg tea.KeyPressMsg) cdChoice {
	switch q.phase {
	case cdChecklist:
		return q.checklistKey(msg)
	case cdMoving, cdFinishing, cdAttaching:
		if msg.String() == "esc" {
			return cdHide
		}
		return cdNothing
	case cdFailed:
		switch msg.String() {
		case "enter":
			return cdChooseYes
		case "esc", "ctrl+c":
			return cdClose
		}
		return cdNothing
	}
	switch msg.String() {
	case "up", "down", "ctrl+p", "ctrl+n", "tab", "shift+tab":
		q.touched = true
		if q.canMove() {
			q.yes = !q.yes
		}
	case "enter":
		if q.yes && q.canMove() {
			return cdChooseYes
		}
		return cdChooseNo
	case "esc", "ctrl+c":
		return cdClose
	}
	return cdNothing
}

// cdBoxWidth is the box's width on a screen width columns wide: 60, or the
// screen less two under 64 columns.
func cdBoxWidth(width int) int {
	if width < 64 {
		return max(20, width-2)
	}
	return 60
}

// view draws the box, width columns wide and height rows tall at most.
func (q *cdQuestion) view(width, height int) []string {
	if q.listed {
		return q.checklistView(width, height)
	}
	outer := cdBoxWidth(width)
	inner := outer - 6 // a border and two spaces each side
	var body []string
	wrap := func(style func(string) string, text string) {
		for line := range strings.SplitSeq(ansi.Wrap(text, inner, " "), "\n") {
			body = append(body, style(line))
		}
	}
	plain := func(s string) string { return s }
	faint := func(s string) string { return DefaultStyles.Faint.Render(s) }
	host := q.host()
	face := connectingFace(host, q.frame)

	body = append(body, "")
	wrap(func(s string) string { return DefaultStyles.Muted.Render(s) }, q.target)
	wrap(plain, cdQuestionText)
	wrap(faint, cdQuestionNote)
	body = append(body, "")
	var keys []hint
	switch q.phase {
	case cdAsking:
		body = append(body, q.choices(inner)...)
		verb := "cd"
		if q.yes {
			verb = "move"
		}
		keys = []hint{{"esc", "cancel"}, {"enter", verb}}
	case cdMoving:
		body = append(body, DefaultStyles.Muted.Render("moving to "+host)+" "+DefaultStyles.Agent.Render(face))
		wrap(faint, q.progress())
		keys = []hint{{"esc", "hide · the move goes on"}}
	case cdAttaching:
		body = append(body, DefaultStyles.Success.Render("moved")+DefaultStyles.Muted.Render(" · opening it on "+host)+" "+DefaultStyles.Agent.Render(face))
		keys = []hint{{"esc", "hide"}}
	case cdFailed:
		wrap(func(s string) string { return DefaultStyles.Error.Render(s) }, q.failure)
		wrap(faint, "the session stays here, as it was.")
		keys = []hint{{"esc", "close"}, {"enter", "retry"}}
	}
	body = append(body, "")
	hints := cdKeys(keys)
	body = append(body, strings.Repeat(" ", max(0, inner-ansi.StringWidth(hints)))+hints, "")
	return cdFrame("/cd", body, outer)
}

// choices are the yes and no lines, the highlighted one marked, each with
// the facts that decide it under it.
func (q *cdQuestion) choices(inner int) []string {
	host := q.host()
	var rows []string
	line := func(selected bool, label, aside string) string {
		switch {
		case selected:
			return DefaultStyles.Prompt.Render("› " + label)
		case aside != "":
			return DefaultStyles.Faint.Render("  "+label) + "   " + aside
		}
		return DefaultStyles.Muted.Render("  " + label)
	}
	detail := func(text string) {
		for l := range strings.SplitSeq(ansi.Wrap(text, inner-4, " "), "\n") {
			rows = append(rows, "    "+DefaultStyles.Faint.Render(l))
		}
	}
	switch {
	case q.checking():
		rows = append(rows, line(false, "yes", DefaultStyles.Faint.Render("checking "+host+" ")+DefaultStyles.Agent.Render(connectingFace(host, q.frame))))
	case !q.canMove():
		rows = append(rows, line(false, "yes", DefaultStyles.Muted.Render("unavailable")))
		reason := q.failure
		if q.preflight != nil {
			reason = q.preflight.Reason
		}
		if reason == "" {
			reason = "no albedo daemon answered on " + host
		}
		detail(reason)
	default:
		rows = append(rows, line(q.yes, "yes", ""))
		detail(q.facts())
	}
	rows = append(rows, line(!q.yes, "no", ""))
	return rows
}

// facts say what yes moves: the sessions, the bytes, and where it lands.
func (q *cdQuestion) facts() string {
	p := q.preflight
	parts := []string{counted(max(1, len(p.Sessions)), "session")}
	if p.Bytes != nil {
		parts = append(parts, sizeText(*p.Bytes))
	}
	text := strings.Join(parts, ", ") + " with memory and work items move to " + q.host() + "'s daemon"
	if p.Home != "" {
		text += " (" + p.Home + ")"
	}
	return text + "; this machine keeps a read-only record."
}

func (q *cdQuestion) progress() string {
	m := q.move
	state := m.State
	switch state {
	case "", "checking":
		state = "checking"
	case "copying":
		if m.BytesTotal > 0 {
			state = fmt.Sprintf("copying %s of %s", sizeText(m.BytesDone), sizeText(m.BytesTotal))
		}
	}
	if m.Reason != "" {
		state += " · " + m.Reason
	}
	return state
}

// statusText is the move as one line, for the status line under a hidden
// box.
func (q *cdQuestion) statusText() string {
	switch q.phase {
	case cdMoving:
		return "moving to " + q.host() + " · " + q.progress()
	case cdFinishing:
		return "finishing the move to " + q.host()
	case cdAttaching:
		return "moved · opening it on " + q.host()
	}
	return ""
}

func cdKeys(keys []hint) string {
	parts := make([]string, len(keys))
	for i, k := range keys {
		parts[i] = DefaultStyles.Muted.Render(k.key) + " " + DefaultStyles.Faint.Render(k.does)
	}
	return strings.Join(parts, "   ")
}

// cdFrame draws body in a rounded box outer columns wide, title in its top
// edge.
func cdFrame(title string, body []string, outer int) []string {
	inner := outer - 2
	decor := DefaultStyles.Decor.Render
	head := "─ " + title + " "
	top := decor("╭─ ") + DefaultStyles.Bold.Render(title) + decor(" "+strings.Repeat("─", max(0, inner-ansi.StringWidth(head)))+"╮")
	rows := []string{top}
	for _, line := range body {
		line = ansi.Truncate(line, inner-4, "…")
		rows = append(rows, decor("│")+"  "+line+strings.Repeat(" ", max(0, inner-4-ansi.StringWidth(line)))+"  "+decor("│"))
	}
	return append(rows, decor("╰"+strings.Repeat("─", inner)+"╯"))
}

// overlay lays box centred over the screen, which steps back to the faint
// ink under it.
func overlay(screen string, box []string, width, height int) string {
	lines := strings.Split(screen, "\n")
	for len(lines) < height {
		lines = append(lines, "")
	}
	boxWidth := 0
	for _, b := range box {
		boxWidth = max(boxWidth, ansi.StringWidth(b))
	}
	left := max(0, (width-boxWidth)/2)
	top := max(0, (height-len(box))/2)
	for i, line := range lines {
		plain := ansi.Strip(line)
		if i < top || i >= top+len(box) {
			lines[i] = DefaultStyles.Decor.Render(plain)
			continue
		}
		before := ansi.Truncate(plain, left, "")
		before += strings.Repeat(" ", left-ansi.StringWidth(before))
		after := ansi.TruncateLeft(plain, left+boxWidth, "")
		lines[i] = DefaultStyles.Decor.Render(before) + box[i-top] + DefaultStyles.Decor.Render(after)
	}
	return strings.Join(lines, "\n")
}

// sizeText is a byte count as a person reads it.
func sizeText(n int64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	value, suffix := float64(n)/unit, "KiB"
	for _, next := range []string{"MiB", "GiB", "TiB"} {
		if value < unit {
			break
		}
		value, suffix = value/unit, next
	}
	return fmt.Sprintf("%.1f %s", value, suffix)
}
