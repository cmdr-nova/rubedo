package tui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/tui/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// setDoc takes a document and its rows, keeping the cursor on the row it was on.
func (m *PageViewModel) setDoc(doc *PageDocument) {
	m.Doc = doc
	var rows []listEntry
	if doc != nil {
		rows = make([]listEntry, len(doc.Rows))
		for i, row := range doc.Rows {
			rows[i] = pageEntry(row)
		}
	}
	m.setRows(rows)
}

// focusRow moves the cursor to row id when the list shows it.
func (m *PageViewModel) focusRow(id string) {
	if i := slices.IndexFunc(m.shown, func(s listShown) bool { return m.rows[s.row].key == id }); i >= 0 {
		m.Cursor = i
	}
}

// pageEntry is how a row reads in the list: its tone dot in front, its text,
// its quiet #id at the edge, grouped under its badge.
func pageEntry(row PageRow) listEntry {
	tag := ""
	if id := rowID(row); id != "" {
		tag = chrome.DefaultStyles.Faint.Render(id)
	}
	return listEntry{
		key:     row.ID,
		section: row.Badge,
		lead:    toneGlyph(row.Tone),
		name:    row.Text,
		tag:     tag,
		faint:   row.Tone == ToneMuted,
		search:  []string{row.ID, row.Badge},
		detail:  func(width int) []string { return pageDetail(row, width) },
	}
}

// toneGlyph is the dot a row wears for its tone; plain rows get a quiet one.
func toneGlyph(tone PageTone) string {
	switch tone {
	case ToneWarning, ToneActive:
		return toneStyle(tone).Render("●")
	case TonePlain, ToneMuted:
		return chrome.DefaultStyles.Faint.Render("·")
	}
	return chrome.DefaultStyles.Faint.Render("·")
}

// pageDetail is a row's pane: its text over its badge and id, then its
// detail paragraphs (and any fenced code blocks, faint and indented) wrapped to
// the pane.
func pageDetail(row PageRow, width int) []string {
	var metaParts []string
	if row.Badge != "" {
		metaParts = append(metaParts, row.Badge)
	}
	if id := rowID(row); id != "" {
		metaParts = append(metaParts, id)
	}
	lines := paneTitle(row.Text, strings.Join(metaParts, " · "), width)
	return append(lines, pageDetailBody(row.Detail, width)...)
}

func pageDetailBody(detail string, width int) []string {
	var lines []string
	inFence := false
	needGap := false
	for raw := range strings.SplitSeq(detail, "\n") {
		line := strings.ReplaceAll(strings.TrimRight(raw, "\r"), "\t", "    ")
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "```") {
			inFence = !inFence
			needGap = len(lines) > 0
			continue
		}
		if !inFence && trimmed == "" {
			needGap = len(lines) > 0
			continue
		}
		if needGap || len(lines) == 0 {
			lines = append(lines, "")
			needGap = false
		}
		if inFence && trimmed == "" {
			lines = append(lines, "")
			continue
		}
		for part := range strings.SplitSeq(ansi.Wrap(line, max(1, width), ""), "\n") {
			if inFence {
				part = chrome.DefaultStyles.Faint.Render(part)
			}
			lines = append(lines, part)
		}
	}
	return lines
}

// hasDetail reports whether any row has a detail, the only case the pane shows.
func (m *PageViewModel) hasDetail() bool {
	return m.Doc != nil && slices.ContainsFunc(m.Doc.Rows, func(r PageRow) bool { return r.Detail != "" })
}

// emptyText is what the list says when it has no rows.
func (m *PageViewModel) emptyText() string {
	switch {
	case m.Doc != nil:
		return m.Doc.Empty
	case m.Error != "":
		return strings.TrimPrefix(m.Command, "/") + " did not load"
	}
	return "loading " + strings.TrimPrefix(m.Command, "/") + "…"
}

// toneStyle is the color a badge wears for its tone.
func toneStyle(tone PageTone) lipgloss.Style {
	switch tone {
	case ToneActive:
		return chrome.DefaultStyles.Success
	case ToneWarning:
		return chrome.DefaultStyles.Warning
	case ToneMuted:
		return chrome.DefaultStyles.Faint
	case TonePlain:
		return chrome.DefaultStyles.Muted
	}
	return chrome.DefaultStyles.Muted
}

// rowID is the quiet #id a row shows, unless its id is its text.
func rowID(row PageRow) string {
	if row.ID != row.Text {
		return "#" + row.ID
	}
	return ""
}

// pageNotice picks the wording for a finished action: the daemon's message
// when it sent one, else the action's label.
func pageNotice(msg pageActionExecutedMsg) string {
	notice := fmt.Sprintf("%s completed", msg.Action.Label)
	if msg.Message != "" {
		return msg.Message
	}
	return notice
}

// Page draws the rows beside the highlighted row's detail; a prompt or a
// question takes the footer, and the filter rests while one is open.
func (m *PageViewModel) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *PageViewModel) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := cmp.Or(m.Width, 80)
	lv := m.listView
	lv.Empty = m.emptyText()
	if m.Mode != modeBrowse {
		lv.input.Blur()
	}
	right := ""
	if m.Doc != nil {
		right = chrome.DefaultStyles.Faint.Render(m.Doc.Summary)
	}
	f := lv.frame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(m.Command), right, m.footer(render, width))
	if m.Doc != nil && len(m.Doc.Rows) > 0 && !m.hasDetail() {
		f.Detail = nil
	}
	return f
}

// prompt is the line above the keys where an action asks for what it needs,
// blank while browsing or asking a question.
func (m *PageViewModel) prompt() string {
	if m.Mode == modeActions {
		labels := make([]string, len(m.Doc.Actions))
		for i, action := range m.Doc.Actions {
			labels[i] = action.Label
			if i == m.ActionIndex {
				labels[i] = "[" + action.Label + "]"
			}
		}
		return " Actions: " + strings.Join(labels, " · ")
	}
	if m.CurrentAction == nil {
		return ""
	}
	switch m.Mode {
	case modeChoice:
		var options []string
		for i, opt := range m.fieldChoices() {
			label := " " + opt + " "
			if i == m.ChoiceIndex {
				label = chrome.SelectedLine(label, 0)
			}
			options = append(options, label)
		}
		return " " + chrome.DefaultStyles.Prompt.Render(m.actionTitle()) + " " + chrome.PromptLead() + strings.Join(options, "")
	case modeText:
		return m.textLead() + m.TextInput.View()
	case modeBrowse, modeConfirm, modeActions:
		return ""
	}
	return ""
}

// actionTitle is the open action's label and the #id of the row it acts on.
func (m *PageViewModel) actionTitle() string {
	act := m.CurrentAction
	if row := m.currentRow(); act.Row && row != nil {
		if id := rowID(*row); id != "" {
			return act.Label + " " + id
		}
	}
	return act.Label
}

// textLead is what a text prompt says before its field.
func (m *PageViewModel) textLead() string {
	if m.CurrentAction == nil {
		return ""
	}
	field := cmp.Or(m.currentField().Label, m.CurrentAction.Label)
	return " " + chrome.DefaultStyles.Prompt.Render(m.actionTitle()+" · "+field) + " " + chrome.PromptLead()
}

// footer is the prompt or question above the keys and one status: a failure,
// a notice, or work in flight.
func (m *PageViewModel) footer(render chrome.FooterRenderer, width int) string {
	if m.Mode == modeConfirm {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	line := render(width, m.hints(), status, urgent)
	if prompt := m.prompt(); prompt != "" {
		return prompt + "\n" + line
	}
	return line
}

// status is the footer's state beside the keys; an urgent one takes a row of
// its own when the keys do not leave room for it.
func (m *PageViewModel) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Busy:
		return chrome.DefaultStyles.Busy.Render("working…"), true
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	}
	return "", false
}

// hints is the keys for the mode the page is in, most important first.
func (m *PageViewModel) hints() []chrome.Hint {
	switch {
	case m.Busy:
		return []chrome.Hint{{Key: "esc", Does: "back"}}
	case m.Doc == nil:
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	case m.Mode == modeText:
		return []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "esc", Does: "cancel"}}
	case m.Mode == modeChoice:
		return []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "choose"}, {Key: "enter", Does: "apply"}, {Key: "esc", Does: "cancel"}}
	case m.Mode == modeActions:
		return []chrome.Hint{{Key: chrome.VerticalKeys, Does: "action"}, {Key: "enter", Does: "choose"}, {Key: "esc", Does: "cancel"}}
	}
	return m.browseHints()
}

// browseHints lists the first two of the row's chords, the menu that lists
// them all, the rest of the chords, then refresh, and esc last.
func (m *PageViewModel) browseHints() []chrome.Hint {
	var hints, chords []chrome.Hint
	if len(m.rows) > 1 {
		hints = append(hints, chrome.Hint{Key: chrome.VerticalKeys, Does: "select"})
	}
	for _, act := range m.Doc.Actions {
		if act.Key != "" && (!act.Row || m.currentRow() != nil) {
			chords = append(chords, chrome.Hint{Key: act.Key, Does: act.Label})
		}
	}
	first := min(2, len(chords))
	hints = append(hints, chords[:first]...)
	if len(m.Doc.Actions) > 0 {
		hints = append(hints, chrome.Hint{Key: "ctrl+a", Does: "actions"})
	}
	hints = append(hints, chords[first:]...)
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

func (m *PageViewModel) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
