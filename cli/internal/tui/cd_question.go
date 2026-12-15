package tui

import (
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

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
// its kernel there, as /cd always did. A session the target can only run on
// another of its profiles lists them under yes, to pick one. ↑↓ moves
// between the lines, enter does the highlighted one, esc changes nothing.
type cdQuestion struct {
	mouseHints []chrome.Hint
	retry      *WorkspaceRetry
	preflight  *daemon.TransferPreflight
	// profiles is the target profile picked for each session that can't
	// run there on its own, sent with the move.
	profiles   map[string]string
	sessionID  string
	target     string
	transferID string
	// failure is why the move failed, or why the preflight could not say.
	failure string
	move    daemon.Move
	gen     int64
	frame   int
	phase   cdPhase
	// option, from 1, is a highlighted line of pickOptions; at 0 yes is the
	// highlight, or no. touched says a key moved it before the preflight
	// answered, so the answer leaves it where it is.
	option       int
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

// unavailable is why yes can't be chosen, and the daemon's own words under
// it when why is a reading of them.
func (q *cdQuestion) unavailable() (why, words string) {
	reason := q.failure
	if q.preflight != nil {
		reason = q.preflight.Reason
	}
	if reason == "" {
		return "no albedo daemon answered on " + q.host(), ""
	}
	if q.preflight != nil {
		if read := cdRefusal(q.preflight.Code, q.host()); read != "" {
			return read, reason
		}
	}
	return reason, ""
}

// failed is why the move failed, and the daemon's own words under it when
// why is a reading of them.
func (q *cdQuestion) failed() (why, words string) {
	if q.move.State == "failed" {
		if read := cdRefusal(q.move.ErrorCode, q.host()); read != "" {
			return read, q.move.Error
		}
	}
	return q.failure, ""
}

// cdRefusal reads a target's refusal of what this daemon sends for a
// person, or is empty for other codes, whose detail says it already.
func cdRefusal(code, host string) string {
	switch code {
	case daemon.TransferTargetOlder:
		return "The target daemon is older than this one and can't accept this session. Update albedo on " + host + "."
	case daemon.TransferUnsupported:
		return "The daemon on " + host + " can't carry this session's data. It may be older than this one, or one of its extensions failed to load there."
	case daemon.TransferExtensionUnavailable:
		return "An extension this session uses isn't available on " + host + ": it failed to load there."
	}
	return ""
}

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
	q.option = 0
	q.profiles = nil
	for _, r := range q.picks() {
		if q.profiles == nil {
			q.profiles = map[string]string{}
		}
		q.profiles[r.SessionID] = r.Alternatives[0]
	}
}

// picks are the moving sessions that run on the target only on another of
// its profiles, each to pick one for.
func (q *cdQuestion) picks() []daemon.RunsThere {
	if !q.canMove() {
		return nil
	}
	var picks []daemon.RunsThere
	for _, r := range q.preflight.RunsThere {
		if !r.OK && len(r.Alternatives) > 0 {
			picks = append(picks, r)
		}
	}
	return picks
}

// cdOption is one profile line under yes: session runs there on profile.
type cdOption struct{ session, profile string }

// pickOptions are the lines of every pick, in the order the box shows them.
func (q *cdQuestion) pickOptions() []cdOption {
	var options []cdOption
	for _, r := range q.picks() {
		for _, profile := range r.Alternatives {
			options = append(options, cdOption{r.SessionID, profile})
		}
	}
	return options
}

// step moves the highlight by delta through yes, the profile lines and no,
// wrapping round. It stays on no while yes is unavailable.
func (q *cdQuestion) step(delta int) {
	if !q.canMove() {
		return
	}
	n := len(q.pickOptions()) + 2
	at := n - 1 // no
	switch {
	case q.option > 0:
		at = q.option
	case q.yes:
		at = 0
	}
	at = (at + delta + n) % n
	q.yes, q.option = at == 0, 0
	if at > 0 && at < n-1 {
		q.option = at
	}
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
	case cdAsking:
	}
	switch msg.String() {
	case "down", "ctrl+n", "tab":
		q.touched = true
		q.step(1)
	case "up", "ctrl+p", "shift+tab":
		q.touched = true
		q.step(-1)
	case "enter":
		if q.option > 0 {
			o := q.pickOptions()[q.option-1]
			q.profiles[o.session] = o.profile
			return cdNothing
		}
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

// cdTightest is the most a box gives up to fit a short screen.
const cdTightest = 3

// view draws the box, width columns wide and height rows tall at most: a box
// that does not fit drops the note, then the gaps between picks, then the
// facts past their first line and its outer gaps.
func (q *cdQuestion) view(width, height int) []string {
	if q.listed {
		return q.checklistView(width, height)
	}
	for tight := 0; ; tight++ {
		if box := q.draw(width, height, tight); len(box) <= height || tight == cdTightest {
			return box
		}
	}
}

// draw is the box with tight steps of view's dropped.
func (q *cdQuestion) draw(width, height, tight int) []string {
	outer := cdBoxWidth(width)
	inner := outer - 6 // a border and two spaces each side
	var body []string
	wrap := func(style func(string) string, text string) {
		for line := range strings.SplitSeq(ansi.Wrap(plainText(text), inner, " "), "\n") {
			body = append(body, style(line))
		}
	}
	plain := func(s string) string { return s }
	faint := func(s string) string { return chrome.DefaultStyles.Faint.Render(s) }
	host := sessionText(q.host())
	face := connectingFace(host, q.frame)

	if tight < cdTightest {
		body = append(body, "")
	}
	wrap(func(s string) string { return chrome.DefaultStyles.Muted.Render(s) }, q.target)
	wrap(plain, cdQuestionText)
	if tight < 1 {
		wrap(faint, cdQuestionNote)
	}
	body = append(body, "")
	head := len(body)
	var keys []chrome.Hint
	switch q.phase {
	case cdAsking:
		body = append(body, q.choices(inner, tight)...)
		verb := "cd"
		switch {
		case q.option > 0:
			verb = "pick"
		case q.yes:
			verb = "move"
		}
		keys = []chrome.Hint{{Key: "enter", Does: verb}, {Key: "esc", Does: "cancel"}}
	case cdMoving:
		body = append(body, chrome.DefaultStyles.Muted.Render("moving to "+host)+" "+chrome.DefaultStyles.Agent.Render(face))
		wrap(faint, q.progress())
		keys = []chrome.Hint{{Key: "esc", Does: "hide · the move goes on"}}
	case cdAttaching:
		body = append(body, chrome.DefaultStyles.Success.Render("moved")+chrome.DefaultStyles.Muted.Render(" · opening it on "+host)+" "+chrome.DefaultStyles.Agent.Render(face))
		keys = []chrome.Hint{{Key: "esc", Does: "hide"}}
	case cdFailed:
		why, words := q.failed()
		wrap(func(s string) string { return chrome.DefaultStyles.Error.Render(s) }, why)
		wrap(faint, "the session stays here, as it was.")
		if words != "" {
			body = append(body, "")
			wrap(faint, words)
		}
		keys = []chrome.Hint{{Key: "enter", Does: "retry"}, {Key: "esc", Does: "close"}}
	case cdChecklist, cdFinishing:
	}
	body = append(body, "")
	q.mouseHints = keys
	hints := cdKeys(keys)
	body = append(body, strings.Repeat(" ", max(0, inner-ansi.StringWidth(hints)))+hints)
	if tight < cdTightest {
		body = append(body, "")
	}
	if tight == cdTightest {
		return fitCDFrame(body[:head], body[head:], outer, height)
	}
	return cdFrame("/cd", body, outer)
}

// choices are the yes and no lines, the highlighted one marked, each with
// the facts that decide it under it, as tight as view asks.
func (q *cdQuestion) choices(inner, tight int) []string {
	host := sessionText(q.host())
	var rows []string
	line := func(selected bool, label, aside string) string {
		switch {
		case selected:
			return chrome.DefaultStyles.Prompt.Render("› " + label)
		case aside != "":
			return chrome.DefaultStyles.Faint.Render("  "+label) + "   " + aside
		}
		return chrome.DefaultStyles.Muted.Render("  " + label)
	}
	detail := func(text string) {
		for l := range strings.SplitSeq(ansi.Wrap(plainText(text), inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(l))
		}
	}
	switch {
	case q.checking():
		rows = append(rows, line(false, "yes", chrome.DefaultStyles.Faint.Render("checking "+host+" ")+chrome.DefaultStyles.Agent.Render(connectingFace(host, q.frame))))
	case !q.canMove():
		rows = append(rows, line(false, "yes", chrome.DefaultStyles.Muted.Render("unavailable")))
		why, words := q.unavailable()
		if words == "" {
			detail(why)
			break
		}
		for l := range strings.SplitSeq(ansi.Wrap(plainText(why), inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render(l))
		}
		detail(words)
	default:
		rows = append(rows, line(q.yes, "yes", ""))
		if tight < cdTightest {
			detail(q.facts())
		} else {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(ansi.Truncate(sessionText(q.facts()), inner-4, "…")))
		}
		rows = append(rows, q.pickRows(inner, tight >= 2)...)
	}
	rows = append(rows, line(!q.yes && q.option == 0, "no", ""))
	return rows
}

// pickRows are, for each session that needs a pick, why it can't run on
// its own profile there and the target's profiles it can run on, the
// picked one filled in; gapless leaves out the blank lines around each.
func (q *cdQuestion) pickRows(inner int, gapless bool) []string {
	var rows []string
	n := 0
	for _, r := range q.picks() {
		if !gapless {
			rows = append(rows, "")
		}
		rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render(sessionText(r.Name)+" · "+sessionText(r.Model)))
		for l := range strings.SplitSeq(ansi.Wrap(plainText(r.Reason)+"; run it there on", inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(l))
		}
		for _, profile := range r.Alternatives {
			n++
			mark := "○ "
			if q.profiles[r.SessionID] == profile {
				mark = "● "
			}
			label := sessionText(profile)
			switch {
			case q.option == n:
				rows = append(rows, "    "+chrome.DefaultStyles.Prompt.Render("› "+mark+label))
			case mark == "● ":
				rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render("  "+mark+label))
			default:
				rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render("  "+mark+label))
			}
		}
	}
	if len(rows) > 0 && !gapless {
		rows = append(rows, "")
	}
	return rows
}

// facts say what yes moves: the sessions and where it lands.
func (q *cdQuestion) facts() string {
	p := q.preflight
	text := counted(max(1, len(p.Sessions)), "session") + " with memory and work items move to " + q.host() + "'s daemon"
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
	case cdAsking, cdChecklist, cdFailed:
		return ""
	}
	return ""
}

func cdKeys(keys []chrome.Hint) string {
	return chrome.KeyHints(keys...)
}

// Keep the destination and question fixed. When choices overflow, move
// their window with the keyboard focus and keep the action hints below it.
func fitCDFrame(head, body []string, width, height int) []string {
	if len(head)+len(body)+2 <= height {
		return cdFrame("/cd", append(head, body...), width)
	}
	compact := func(rows []string) []string {
		return slices.DeleteFunc(rows, func(s string) bool { return strings.TrimSpace(s) == "" })
	}
	head, body = compact(head), compact(body)
	room := height - 2 - len(head)
	if len(body) > room && room >= 2 {
		choices, keys := body[:len(body)-1], body[len(body)-1]
		selected := slices.IndexFunc(choices, func(s string) bool {
			return strings.HasPrefix(strings.TrimSpace(ansi.Strip(s)), "›")
		})
		start := windowStart(len(choices), selected, room-1)
		body = slices.Concat(choices[start:start+room-1], []string{keys})
	}
	return cdFrame("/cd", append(head, body...), width)
}

// cdFrame draws body in a rounded box outer columns wide, title in its top
// edge.
func cdFrame(title string, body []string, outer int) []string {
	inner := outer - 2
	decor := chrome.DefaultStyles.Decor.Render
	head := "─ " + title + " "
	top := decor("╭─ ") + chrome.DefaultStyles.Bold.Render(title) + decor(" "+strings.Repeat("─", max(0, inner-ansi.StringWidth(head)))+"╮")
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
	return terminalui.Dialog(screen, box, width, height, chrome.DefaultStyles.Decor)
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

func dialogShortcut(box []string, hints []chrome.Hint, width, height, x, y int) (string, int) {
	if len(box) < 3 || len(hints) == 0 {
		return "", 0
	}
	row := len(box) - 2
	for row > 0 && strings.Trim(ansi.Strip(box[row]), " │") == "" {
		row--
	}
	if row >= height || y != max(0, (height-len(box))/2)+row {
		return "", 0
	}
	line := ansi.Strip(box[row])
	text := ansi.Strip(cdKeys(hints))
	before, after, ok := strings.Cut(line, text)
	if !ok || strings.Trim(after, " │") != "" {
		return "", 0
	}
	x -= max(0, (width-ansi.StringWidth(box[0]))/2) + ansi.StringWidth(before)
	for _, hint := range hints {
		w := ansi.StringWidth(cdKeys([]chrome.Hint{hint}))
		if x >= 0 && x < w {
			return hint.Key, x
		}
		x -= w + 3
	}
	return "", 0
}
