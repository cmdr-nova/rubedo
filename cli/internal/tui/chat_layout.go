package tui

import (
	"strings"

	"github.com/charmbracelet/x/ansi"
)

func wrapOrChunkLine(line string, width int) []string {
	if width <= 0 {
		width = 80
	}
	if ansi.StringWidth(line) <= width {
		return []string{line}
	}
	rows := wrapLineWords(line, width)
	return reopenRowStyles(rows)
}

func wrapLineWords(line string, width int) []string {
	// Match wrap-ansi's hard:true, trim:false word placement: a separator
	// consumes a cell before deciding whether the next word fits.
	words := strings.Split(line, " ")
	rows := []string{""}
	used := 0
	for i, word := range words {
		if i > 0 {
			rows, used = appendSeparatorSpace(rows, used, width)
		}
		rows, used = appendWrappedWord(rows, word, used, width)
	}
	return rows
}

func appendSeparatorSpace(rows []string, used, width int) ([]string, int) {
	if used >= width {
		rows = append(rows, "")
		used = 0
	}
	rows[len(rows)-1] += " "
	return rows, used + 1
}

func appendWrappedWord(rows []string, word string, used, width int) ([]string, int) {
	wordWidth := ansi.StringWidth(word)
	if wordWidth > width {
		remaining := width - used
		breaksHere := 1 + (wordWidth-remaining-1)/width
		breaksNext := (wordWidth - 1) / width
		if breaksNext < breaksHere {
			rows = append(rows, "")
		}
		wrapped := strings.Split(ansi.Hardwrap(rows[len(rows)-1]+word, width, true), "\n")
		rows[len(rows)-1] = wrapped[0]
		rows = append(rows, wrapped[1:]...)
		return rows, ansi.StringWidth(rows[len(rows)-1])
	}
	if used+wordWidth > width && used > 0 && wordWidth > 0 {
		rows = append(rows, "")
		used = 0
	}
	rows[len(rows)-1] += word
	return rows, used + wordWidth
}

// reopenRowStyles ensures every viewport row can be rendered alone after a
// history scroll by reopening styles that cross a physical wrap, as wrap-ansi
// does for the TS rows.
func reopenRowStyles(rows []string) []string {
	style := ""
	for i, row := range rows {
		if style != "" {
			rows[i] = style + row
		}
		style = advanceRowStyle(style, row)
		if style != "" && i < len(rows)-1 {
			rows[i] += "\x1b[0m"
		}
	}
	return rows
}

func advanceRowStyle(style, row string) string {
	for _, code := range sgrCode.FindAllString(row, -1) {
		if code == "\x1b[0m" || code == "\x1b[m" {
			style = ""
		} else {
			style += code
		}
	}
	return style
}

func (m *ChatModel) promptLines() int {
	lineCount := m.TextArea.LineCount()
	if lineCount <= 1 {
		return max(1, m.TextArea.LineInfo().Height)
	}
	cp := m.TextArea
	for cp.Line() > 0 {
		cp.CursorUp()
	}
	total := 0
	for line := range lineCount {
		total += cp.LineInfo().Height
		if line < lineCount-1 {
			curr := cp.Line()
			for cp.Line() == curr {
				beforeRow := cp.LineInfo().RowOffset
				cp.CursorDown()
				if cp.Line() == curr && cp.LineInfo().RowOffset == beforeRow {
					break
				}
			}
		}
	}
	return max(1, total)
}

func (m *ChatModel) maxPromptHeight() int {
	if m.Height > 0 {
		return max(1, min(6, (m.Height-8)/2))
	}
	return 6
}

func (m *ChatModel) promptHeight() int {
	return min(m.promptLines(), m.maxPromptHeight())
}

// chatLayout measures the rows shared by the transcript, editor and its menu.
type chatLayout struct {
	transcriptTop, transcriptHeight  int
	editorTop, editorHeight, menuTop int
	inputRows                        int
}

func (m *ChatModel) chatLayout() chatLayout {
	l := chatLayout{transcriptTop: 2 + m.noticeChromeRows()}
	extras := 0
	switch {
	case len(m.effortOptions) != 0:
		l.inputRows = 4 + m.effortVisibleRows()
	case m.questions.focused():
		l.inputRows = len(m.questions.dockRows(m.chatWidth(), m.Height))
	default:
		width := m.chatWidth()
		extras = m.chipHeight() + len(m.questions.stowedRows(width)) + len(m.localPrompt.Rows(width)) + len(m.movedRows(width)) + len(m.editRows(width))
		l.editorHeight = m.promptHeight()
		menu := min(4, len(m.CommandMenu.Matches(m.TextArea.Value(), m.composerCursor())))
		l.inputRows = extras + l.editorHeight + menu
	}
	// Status and top rule precede the editor; bottom rule and footer follow.
	l.transcriptHeight = max(1, m.Height-l.transcriptTop-4-l.inputRows)
	l.editorTop = l.transcriptTop + l.transcriptHeight + 2 + extras
	l.menuTop = l.editorTop + l.editorHeight
	return l
}

// chipHeight is the rows the attachment strip takes above the composer.
func (m *ChatModel) chipHeight() int {
	if len(m.chips()) == 0 {
		return 0
	}
	return chipRows
}

// pane is the transcript's window: its size and the rows it shows. The rows
// arrive wrapped to the width, so drawing it only joins them.
type pane struct {
	rows          []string
	width, height int
}

func (p *pane) Width() int      { return p.width }
func (p *pane) Height() int     { return p.height }
func (p *pane) SetWidth(w int)  { p.width = w }
func (p *pane) SetHeight(h int) { p.height = h }

// lines is exactly height rows: the shown ones, then blank ones.
func (p *pane) lines() []string {
	lines := make([]string, p.height)
	copy(lines, p.rows)
	return lines
}

// View is the pane as one string, as tests and a sidebar join read it.
func (p *pane) View() string {
	return strings.Join(p.lines(), "\n")
}

func (m *ChatModel) syncLayout() {
	m.TextArea.SetHeight(m.maxPromptHeight())
	m.Viewport.SetHeight(m.chatLayout().transcriptHeight)
	m.refreshViewportContent()
}

func (m *ChatModel) SetSize(width, height int) {
	if m == nil || m.History == nil {
		return
	}
	m.Width, m.Height = max(1, width), max(1, height)

	available := m.chatWidth()
	transcriptWidth := available
	m.layoutSidebar = m.sidebarWidth()
	if m.layoutSidebar > 0 {
		transcriptWidth -= m.layoutSidebar + 2
	}

	m.Viewport.SetWidth(transcriptWidth)
	m.TextArea.SetWidth(available)
	m.TextArea.SetHeight(m.maxPromptHeight())
	m.Viewport.SetHeight(m.chatLayout().transcriptHeight)

	// settled rows are rendered at the body width alone, so only a new body
	// width renders them again
	if body := min(100, transcriptWidth); body != m.Renderer.BodyWidth {
		m.Renderer.BodyWidth = body
		m.rebuildSettledLines()
	}
	m.refreshViewportContent()
}
