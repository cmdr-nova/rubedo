package tui

import (
	"cmp"
	"context"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/tui/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func (m *ChatModel) syncViewportHeight() {
	if m == nil || m.History == nil || m.Height <= 0 {
		return
	}
	m.Viewport.SetHeight(m.chatLayout().transcriptHeight)
	m.refreshViewportContent()
}

// settledSpan is how many settled rows an entry contributed to the transcript,
// and where its own first row starts after any burst or separator before it.
type settledSpan struct {
	rows int
	head int
}

// readingAnchor records which transcript row sits at screenRow of the viewport
// before a rebuild, so rebuildSettledLines can place that same row back at
// screenRow after entries are prepended, replaced, retired, or re-wrapped.
type readingAnchor struct {
	row       string
	entry     int
	burst     int
	offset    int
	oldRows   int
	screenRow int
	hasRow    bool
	inHead    bool
	tail      bool
}

func (m *ChatModel) captureAnchor() readingAnchor {
	contentOffset := m.scrollOffset - m.settledOffset
	screenRow := 0
	if contentOffset < 0 {
		screenRow = -contentOffset
		contentOffset = 0
	}
	var row string
	var hasRow bool
	if at := m.scrollOffset + screenRow; at >= 0 && at < len(m.frameLines) {
		row, hasRow = m.frameLines[at], true
	} else if contentOffset < len(m.settledLines) {
		row, hasRow = m.settledLines[contentOffset], true
	}
	target := m.droppedSettledLines + contentOffset
	entries := m.History.Entries()
	pos := 0
	for i, span := range m.settledSpans {
		if target < pos+span.rows {
			inBlock := target - pos
			if inBlock < span.head {
				burst := i
				for burst > 0 && Compact(entries[burst-1], m.Flags) {
					burst--
				}
				return readingAnchor{
					row:       row,
					hasRow:    hasRow,
					entry:     i,
					burst:     burst,
					inHead:    true,
					offset:    inBlock,
					oldRows:   span.head,
					screenRow: screenRow,
				}
			}
			return readingAnchor{
				row:       row,
				hasRow:    hasRow,
				entry:     i,
				offset:    inBlock - span.head,
				oldRows:   span.rows - span.head,
				screenRow: screenRow,
			}
		}
		pos += span.rows
	}
	return readingAnchor{
		row:       row,
		hasRow:    hasRow,
		entry:     len(m.settledSpans),
		tail:      true,
		offset:    target - pos,
		screenRow: screenRow,
	}
}

func placeWithin(rows []string, offset, oldRows int, want string, hasWant bool) int {
	if len(rows) == 0 {
		return 0
	}
	if len(rows) == oldRows {
		return max(0, min(offset, len(rows)-1))
	}
	if hasWant && offset >= 0 && offset < len(rows) && rows[offset] == want {
		return offset
	}
	if fromEnd := len(rows) - (oldRows - offset); hasWant && fromEnd >= 0 && fromEnd < len(rows) && rows[fromEnd] == want {
		return fromEnd
	}
	scaled := max(0, min(len(rows)-1, offset*len(rows)/max(1, oldRows)))
	if hasWant {
		if best, found := nearestMatchingRow(rows, want, scaled); found {
			return best
		}
	}
	return scaled
}

func nearestMatchingRow(rows []string, want string, scaled int) (int, bool) {
	best, bestDist := -1, len(rows)+1
	for i, row := range rows {
		if row != want {
			continue
		}
		dist := i - scaled
		if dist < 0 {
			dist = -dist
		}
		if dist < bestDist {
			best, bestDist = i, dist
		}
	}
	return best, best >= 0
}

func (m *ChatModel) anchorForRetire(firstRetired int) readingAnchor {
	anchor := m.captureAnchor()
	if anchor.entry < firstRetired {
		return anchor
	}
	var prefixRows int
	for _, span := range m.settledSpans[:min(firstRetired, len(m.settledSpans))] {
		prefixRows += span.rows
	}
	target := m.droppedSettledLines + max(0, m.scrollOffset-m.settledOffset)
	return readingAnchor{
		entry:     firstRetired,
		tail:      true,
		offset:    max(0, target-prefixRows),
		screenRow: anchor.screenRow,
	}
}

func (m *ChatModel) replaceHistory(anchor readingAnchor, mutate func()) {
	m.History.SetReading(!m.Follow)
	beforeEvicted := m.History.EvictedCount()
	mutate()
	if evicted := m.History.EvictedCount() - beforeEvicted; evicted > 0 {
		anchor.entry = max(0, anchor.entry-evicted)
		anchor.burst = max(0, anchor.burst-evicted)
	}
	m.burstEpoch++
	m.rebuildSettledLinesWith(anchor)
}

func (m *ChatModel) rebuildSettledLines() {
	m.rebuildSettledLinesWith(m.captureAnchor())
}

func (m *ChatModel) rebuildSettledLinesWith(anchor readingAnchor) {
	m.settledLines = nil
	m.settledLinesBytes = 0
	m.droppedSettledLines = 0
	m.settledSpans = nil
	m.userRows = nil
	m.rebuilding = true
	entries := m.History.Entries()
	// Only a reader scrolled up keeps the blocks: each older page rebuilds
	// everything retained, and reuses what the last rebuild rendered.
	var kept map[settledKey]settledBlock
	if !m.Follow {
		kept = make(map[settledKey]settledBlock, len(entries))
	}
	newTarget := -1
	for i := range entries {
		blockStart := len(m.settledLines)
		block := m.settleEntryBlock(entries[:i], entries[i], kept)
		m.appendRows(entries[i], block)
		if newTarget < 0 {
			if target, ok := anchorTargetForBlock(anchor, i, blockStart, block); ok {
				newTarget = target
			}
		}
	}
	if newTarget < 0 {
		newTarget = len(m.settledLines) + anchor.offset
	}
	m.settled = kept
	m.rebuilding = false
	m.settledOffset = 0
	m.scrollOffset = max(0, newTarget)
	m.trimSettledLines()
	m.settledOffset = len(m.headerLines())
	if !m.Follow {
		m.scrollOffset = max(0, m.settledOffset+m.scrollOffset-anchor.screenRow)
	}
}

func (m *ChatModel) settleEntryBlock(before []HistoryEntry, entry HistoryEntry, kept map[settledKey]settledBlock) settledBlock {
	key, named := m.settledKey(before, entry)
	block, ok := m.settled[key]
	if !named || !ok {
		block.rows, block.head = m.Renderer.Settle(before, entry, m.Flags)
	}
	if named && kept != nil {
		kept[key] = block
	}
	return block
}

func anchorTargetForBlock(anchor readingAnchor, index, blockStart int, block settledBlock) (int, bool) {
	switch {
	case anchor.tail && index == anchor.entry:
		return blockStart + anchor.offset, true
	case anchor.inHead && index == anchor.entry && block.head > 0:
		if anchor.oldRows == 1 {
			return max(0, blockStart+block.head-1), true
		}
		return blockStart + placeWithin(block.rows[:block.head], anchor.offset, anchor.oldRows, anchor.row, anchor.hasRow), true
	case anchor.inHead && index >= anchor.burst && index <= anchor.entry && len(block.rows) > 0:
		return blockStart + block.head, true
	case !anchor.tail && !anchor.inHead && index == anchor.entry:
		if len(block.rows) > block.head {
			return blockStart + block.head + placeWithin(block.rows[block.head:], anchor.offset, anchor.oldRows, anchor.row, anchor.hasRow), true
		}
		return blockStart, true
	}
	return 0, false
}

// headerLines lead the transcript: where older history stands. Their count
// only changes with what is loaded, and refreshViewportContent keeps the
// reading position steady when it does.
func (m *ChatModel) headerLines() []string {
	var line string
	switch {
	case m.loadingOlder:
		line = chrome.DefaultStyles.Faint.Render("↑ loading earlier messages…")
	case m.hasOlder():
		line = chrome.DefaultStyles.Faint.Render("↑ earlier messages load as you scroll up")
	case m.History.TruncationNotice() != "":
		line = chrome.DefaultStyles.Warning.Render(m.History.TruncationNotice())
	default:
		return nil
	}
	return []string{markChrome + m.Renderer.rail(laneNone) + line, ""}
}

// hasOlder is whether scrolling past the top can show more: rows trimmed
// from the rendering, or transcript the daemon has not sent.
func (m *ChatModel) hasOlder() bool {
	_, more := m.olderCursor()
	return m.droppedSettledLines > 0 || more
}

// olderCursor is the row the next older page ends before. Evicted entries
// move it forward: everything up to the newest evicted row is re-read.
func (m *ChatModel) olderCursor() (int64, bool) {
	before, more := m.olderBefore, m.olderMore
	if through := m.History.EvictedThrough(); through > 0 && through >= before {
		before, more = through+1, true
	}
	return before, more && before > 0
}

// settledBlock is an entry's settled rows, head indexing its own first one.
type settledBlock struct {
	rows []string
	head int
}

// settledKey names what an entry's settled rows depend on: the entry, the
// author and time before it, how it joins the entry above, and the burst it
// ends, by the IDs at its ends and how it joins the entry above that.
type settledKey struct {
	workspace      string
	id             string
	burstFirst     string
	burstLast      string
	prior          prior
	flags          DisplayFlags
	burst          int
	epoch          int
	width          int
	follows        lane
	burstFollows   lane
	separated      bool
	burstSeparated bool
}

// settledKey is false for an entry, or a burst end, without an ID to name.
func (m *ChatModel) settledKey(before []HistoryEntry, entry HistoryEntry) (settledKey, bool) {
	key := settledKey{
		workspace:      m.Renderer.Workspace,
		id:             entry.ID,
		burstFirst:     "",
		burstLast:      "",
		prior:          priorOf(before),
		flags:          m.Flags,
		burst:          0,
		epoch:          m.burstEpoch,
		width:          m.Renderer.BodyWidth,
		follows:        0,
		burstFollows:   0,
		separated:      false,
		burstSeparated: false,
	}
	if entry.ID == "" || Compact(entry, m.Flags) {
		return key, false
	}
	if n := len(before); n > 0 {
		key.follows, key.separated = laneOf(before[n-1]), Separated(&before[n-1], entry, m.Flags)
	}
	burst := trailingBurst(before, m.Flags)
	if len(burst) == 0 {
		return key, true
	}
	key.burstFirst, key.burstLast, key.burst = burst[0].ID, burst[len(burst)-1].ID, len(burst)
	if n := len(before) - len(burst); n > 0 {
		key.burstFollows, key.burstSeparated = laneOf(before[n-1]), Separated(&before[n-1], burst[0], m.Flags)
	}
	return key, key.burstFirst != "" && key.burstLast != ""
}

// appendBlock settles entry after the entries before it.
func (m *ChatModel) appendBlock(before []HistoryEntry, entry HistoryEntry) {
	var block settledBlock
	block.rows, block.head = m.Renderer.Settle(before, entry, m.Flags)
	m.appendRows(entry, block)
}

func (m *ChatModel) appendRows(entry HistoryEntry, block settledBlock) {
	if entry.Kind == EntryUser && entry.Source.FromPerson() {
		m.userRows = append(m.userRows, len(m.settledLines)+block.head)
	}
	m.settledSpans = append(m.settledSpans, settledSpan{rows: len(block.rows), head: block.head})
	for _, row := range block.rows {
		m.settledLines = append(m.settledLines, row)
		m.settledLinesBytes += int64(len(row))
	}
	m.trimSettledLines()
}

// trimSettledLines drops the oldest rows past the caps. While you are scrolled
// up the caps stretch by readingSlack and the row you are reading is never
// dropped, so output arriving meanwhile cannot push your place off the top;
// the normal caps apply again once the transcript follows its end.
func (m *ChatModel) trimSettledLines() {
	if m.rebuilding {
		return
	}
	maxLines, maxBytes := MaxSettledLines, int64(MaxSettledLinesBytes)
	if !m.Follow {
		maxLines, maxBytes = maxLines*readingSlack, maxBytes*readingSlack
	}
	dropped := 0
	for len(m.settledLines)-dropped > maxLines || m.settledLinesBytes > maxBytes {
		if dropped >= len(m.settledLines) || !m.Follow && dropped >= m.scrollOffset-m.settledOffset-MaxSettledLines {
			break
		}
		m.settledLinesBytes -= int64(len(m.settledLines[dropped]))
		dropped++
	}

	if dropped > 0 {
		m.droppedSettledLines += dropped
		m.dropLeadingSettled(dropped)
	}
}

func (m *ChatModel) dropLeadingSettled(dropped int) {
	if dropped <= 0 {
		return
	}
	dropped = min(dropped, len(m.settledLines))
	clear(m.settledLines[:dropped])
	m.settledLines = m.settledLines[dropped:]
	m.scrollOffset = max(0, m.scrollOffset-dropped)
	kept := m.userRows[:0]
	for _, row := range m.userRows {
		if row >= dropped {
			kept = append(kept, row-dropped)
		}
	}
	m.userRows = kept
	// Rendered rows own their text: body chunks are concatenated with a
	// nonempty rail; separators retain only small rail strings or empty text.
	fresh := make([]string, len(m.settledLines))
	copy(fresh, m.settledLines)
	clear(m.settledLines)
	m.settledLines = fresh
}

// syncHistoryEviction drops settled spans and rows for entries evicted from the
// front of m.History, keeping settledSpans and settledLines aligned with History.
func (m *ChatModel) syncHistoryEviction(beforeEvicted int) {
	evicted := m.History.EvictedCount() - beforeEvicted
	if evicted <= 0 {
		return
	}
	evicted = min(evicted, len(m.settledSpans))
	var rows int
	for _, span := range m.settledSpans[:evicted] {
		rows += span.rows
	}
	m.settledSpans = slices.Delete(m.settledSpans, 0, evicted)
	if rows <= m.droppedSettledLines {
		m.droppedSettledLines -= rows
		return
	}
	drop := min(len(m.settledLines), rows-m.droppedSettledLines)
	m.droppedSettledLines = 0
	m.settledLinesBytes -= rowBytes(m.settledLines[:drop])
	m.dropLeadingSettled(drop)
}

// replaceSettled swaps the n settled rows at from for rows, and returns how
// many rows the caps then dropped from the top.
func (m *ChatModel) replaceSettled(from, n int, rows []string) int {
	target := m.droppedSettledLines + from
	pos := 0
	for i, span := range m.settledSpans {
		if target >= pos && target < pos+span.rows {
			delta := len(rows) - n
			if target+n <= pos+span.head {
				m.settledSpans[i].head += delta
			}
			m.settledSpans[i].rows += delta
			break
		}
		pos += span.rows
	}
	m.settledLinesBytes += rowBytes(rows) - rowBytes(m.settledLines[from:from+n])
	m.settledLines = slices.Replace(m.settledLines, from, from+n, rows...)
	for i, at := range m.userRows {
		if at >= from+n {
			m.userRows[i] += len(rows) - n
		}
	}
	dropped := m.droppedSettledLines
	m.trimSettledLines()
	return m.droppedSettledLines - dropped
}

func rowBytes(rows []string) int64 {
	var n int64
	for _, row := range rows {
		n += int64(len(row))
	}
	return n
}

func (m *ChatModel) appendSettledEntry(entry HistoryEntry) {
	if Compact(entry, m.Flags) {
		facts := factsOf(entry)
		entry.facts = &facts
	}
	if m.History.Find(entry.ID) >= 0 {
		m.replaceHistory(m.captureAnchor(), func() { m.History.Replace(entry) })
		return
	}
	m.History.SetReading(!m.Follow)
	beforeEvicted := m.History.EvictedCount()
	m.appendBlock(m.History.Entries(), entry)
	m.History.Append(entry)
	m.syncHistoryEviction(beforeEvicted)
}

// settleActiveStream appends assembled text and retains a live thought's last
// line as the compact action until the next action replaces it.
func (m *ChatModel) settleActiveStream() {
	watched := !m.transcript.thinkingSince.IsZero()
	for _, entry := range m.transcript.settle(m.AgentName) {
		if watched && entry.Kind == EntryThinking {
			m.ThoughtProgressText = cmp.Or(thinkingLine(entry.Text), "thinking")
		}
		m.appendSettledEntry(entry)
	}
}

func (m *ChatModel) refreshViewportContent() int {
	if m.Viewport.Height() != m.chatLayout().transcriptHeight {
		m.SetSize(m.Width, m.Height)
		return m.scrollLimit
	}
	m.syncFollowRetention()
	allLines := m.headerLines()
	if !m.Follow {
		// a header growing or shrinking above must not move what you read
		m.scrollOffset = max(0, m.scrollOffset+len(allLines)-m.settledOffset)
	}
	m.settledOffset = len(allLines)
	allLines = append(allLines, m.settledLines...)
	allLines = m.appendLiveTranscriptRows(allLines)
	allLines = append(allLines, m.pendingRows()...)
	m.frameLines = allLines
	return m.sliceViewportRows(allLines)
}

func (m *ChatModel) syncFollowRetention() {
	if !m.Follow {
		m.History.SetReading(true)
		return
	}
	// Reading older history stretched both caps; at the end they return.
	beforeEvicted := m.History.EvictedCount()
	m.History.Trim()
	m.syncHistoryEviction(beforeEvicted)
	m.trimSettledLines()
	m.settled = nil
}

func (m *ChatModel) appendLiveTranscriptRows(allLines []string) []string {
	last, stacks := laneNone, false
	if entries := m.History.Entries(); len(entries) > 0 {
		last = laneOf(entries[len(entries)-1])
		stacks = Compact(entries[len(entries)-1], m.Flags)
		if burst := trailingBurst(entries, m.Flags); len(burst) > 0 {
			if key := m.rowsKey(); key != m.burstRowsKey {
				m.burstRows = m.Renderer.BurstBlock(entries[:len(entries)-len(burst)], burst, m.Flags)
				m.burstRowsKey = key
			}
			allLines = append(allLines, m.burstRows...)
		}
	}
	if m.transcript.activeKind != StreamKindNone && m.transcript.activeText != "" &&
		(m.transcript.activeKind != StreamKindThinking || m.Flags.Thinking) {
		activeEntry := HistoryEntry{Kind: m.transcript.activeEntryKind(), Speaker: m.AgentName, Text: m.transcript.activeText, Live: true}
		allLines = append(allLines, m.liveBlock(activeEntry)...)
		last, stacks = laneOf(activeEntry), false
	}
	if action := m.liveTailAction(); action != "" {
		if len(allLines) > 0 && !stacks {
			allLines = append(allLines, strings.TrimRight(m.Renderer.rail(joint(last, laneBusy)), " "))
		}
		allLines = append(allLines, m.Renderer.rail(laneBusy)+action)
	}
	return allLines
}

// liveTailAction returns the single live-tail slot occupied by the last action
// until another begins.
func (m *ChatModel) liveTailAction() string {
	switch {
	case m.transcript.activeKind == StreamKindThinking && m.transcript.activeText != "" && !m.Flags.Thinking:
		return m.renderThought()
	case m.toolLabel() != "" && (m.latestProgress() != nil || !m.Flags.Tools):
		return m.renderProgress()
	case m.ThoughtProgressText != "" && !m.Flags.Thinking:
		width := max(1, m.Renderer.BodyWidth-m.Renderer.railWidth())
		return markChrome + chrome.DefaultStyles.Faint.Render(ansi.Truncate(m.ThoughtProgressText, width, "…"))
	}
	return ""
}

func (m *ChatModel) sliceViewportRows(allLines []string) int {
	totalLines := len(allLines)
	vpHeight := max(1, m.Viewport.Height())
	maxScroll := max(0, totalLines-vpHeight)
	m.scrollLimit = maxScroll

	var visibleSlice []string
	if m.Follow {
		m.scrollOffset = maxScroll
		visibleSlice = allLines[maxScroll:totalLines]
	} else {
		m.scrollOffset = max(0, min(m.scrollOffset, maxScroll))
		end := min(totalLines, m.scrollOffset+vpHeight)
		if m.scrollOffset < end {
			visibleSlice = allLines[m.scrollOffset:end]
		}
	}
	m.Viewport.rows = visibleSlice
	return maxScroll
}

// rowsKey names what rows drawn after the settled transcript depend on.
func (m *ChatModel) rowsKey() burstRowsKey {
	return burstRowsKey{entries: m.History.Len(), evicted: m.History.EvictedCount(), epoch: m.burstEpoch, width: m.Renderer.BodyWidth, workspace: m.Renderer.Workspace, flags: m.Flags}
}

// liveBlock is the reply streaming in as rows. The blocks of it that are
// finished are framed and wrapped once, so a draw renders only the block still
// growing: the cost of the live reply follows what arrived, not its length.
func (m *ChatModel) liveBlock(entry HistoryEntry) []string {
	if m.Renderer.live == nil {
		m.Renderer.live = &liveRender{}
	}
	live := m.Renderer.live
	grows := entry.Kind == EntryAssistant || entry.Kind == EntryThinking
	key := liveRowsKey{burstRowsKey: m.rowsKey(), text: entry.Text, kind: entry.Kind}
	previous := m.liveRowsKey
	start := time.Now()
	switch {
	case !grows || previous.burstRowsKey != key.burstRowsKey || previous.kind != key.kind ||
		live.ink != chrome.CurrentInk || !strings.HasPrefix(key.text, previous.text):
		// a new reply, one whose transcript end or palette changed under it, or
		// text that is not this reply growing
		live.reset(m.Renderer, m.History.Entries(), entry, m.Flags)
	case key.text != previous.text:
		if !live.grow(m.Renderer, entry, m.Flags) {
			live.reset(m.Renderer, m.History.Entries(), entry, m.Flags)
		}
	}
	m.liveRowsKey, m.liveDrawn = key, start
	m.liveInterval = max(liveFrame, 4*time.Since(start))
	m.liveRows = live.shown
	return m.liveRows
}

// liveRender is the entry streaming in as rows: the rows above its body, then
// the body's finished blocks, framed once, and the block still growing, framed
// again on each draw. shown is what the last draw left on screen.
//
// A finished piece ends at a position in the rendering rather than at a row's
// end: the padding that fills out a row arrives with the piece after it, so the
// line still growing is carried across pieces, and framed with them.
type liveRender struct {
	// rows are the rows of the text so far, shown the same with the block
	// still growing framed on top; line is the row still arriving, and ink the
	// palette the rows were framed for.
	rows   []string
	shown  []string
	line   string
	ink    chrome.Ink
	blocks growingMarkdown
}

// reset renders the entry whole, which is what a new reply and one whose
// rendering changed under it need.
func (l *liveRender) reset(r TranscriptRenderer, before []HistoryEntry, entry HistoryEntry, flags DisplayFlags) {
	l.ink, l.blocks = chrome.CurrentInk, growingMarkdown{}
	l.rows, l.line = r.LiveHead(before, entry, flags), ""
	l.shown = l.rows
	if !l.grow(r, entry, flags) {
		// text that cannot be split into blocks is rendered in one piece
		l.rows, _ = r.Block(before, entry, flags)
		l.shown, l.line = l.rows, ""
	}
}

// grow frames the lines the blocks that finished since the last draw completed,
// and frames the block still growing again on top of them. It reports false
// when the text has to be rendered whole.
func (l *liveRender) grow(r TranscriptRenderer, entry HistoryEntry, flags DisplayFlags) bool {
	faint := entry.Kind == EntryThinking
	if faint && !flags.Thinking {
		// a thought hides its text until tools and thinking are shown
		return true
	}
	finished, open, ok := l.blocks.grow(entry.Text, r.textWidth(), false)
	if !ok {
		return false
	}
	for _, piece := range finished {
		l.line += piece
		at := strings.LastIndexByte(l.line, '\n')
		if at < 0 {
			continue
		}
		l.rows = r.LiveBody(l.rows, entry, l.line[:at], faint)
		l.line = l.line[at+1:]
	}
	l.shown = r.LiveBody(l.rows, entry, l.line+open, faint)
	return true
}

// pendingRows are your messages the daemon has not echoed yet, greyed out at
// the end of the transcript where they will settle. Each follows whatever is
// live above it, so the rails and names join up as they will once settled.
func (m *ChatModel) pendingRows() []string {
	if len(m.pendingUsers) == 0 && len(m.pendingContinuations) == 0 {
		return nil
	}
	before := m.pendingContextEntries()
	var rows []string
	for _, turn := range m.pendingUsers {
		entry := m.pendingUserEntry(turn)
		block, _ := m.Renderer.Block(before, entry, m.Flags)
		rows = append(rows, block...)
		before = append(before, entry)
	}
	for _, id := range slices.Sorted(maps.Keys(m.pendingContinuations)) {
		if m.pendingContinuations[id].Expired {
			entry := HistoryEntry{Kind: EntryError, Text: "Continue operation " + id + " expired; its outcome is unresolved."}
			block, _ := m.Renderer.Block(before, entry, m.Flags)
			rows = append(rows, block...)
		}
	}
	return rows
}

func (m *ChatModel) pendingContextEntries() []HistoryEntry {
	before := slices.Clone(recent(m.History.Entries()))
	if m.transcript.activeKind != StreamKindNone && m.transcript.activeText != "" {
		before = append(before, HistoryEntry{Kind: m.transcript.activeEntryKind(), Speaker: m.AgentName})
	}
	if m.toolLabel() != "" && (m.latestProgress() != nil || !m.Flags.Tools) {
		before = append(before, HistoryEntry{Kind: EntryTool, Speaker: m.AgentName})
	} else if m.ThoughtProgressText != "" && !m.Flags.Thinking {
		before = append(before, HistoryEntry{Kind: EntryThinking, Speaker: m.AgentName})
	}
	return before
}

func (m *ChatModel) pendingUserEntry(turn PendingUserTurn) HistoryEntry {
	state := sending
	if turn.Queued {
		state = queued
	}
	text := turn.Text
	if m.editing != nil && m.editing.id == turn.OperationID {
		state = editing
		text += "\nediting in the composer"
	}
	if turn.Expired {
		state = unresolved
		text += "\nOperation " + turn.OperationID + " expired; its outcome is unknown."
	}
	if turn.BlockingReason != "" && !turn.Expired {
		text += "\nWaiting: " + turn.BlockingReason
	}
	return HistoryEntry{Kind: EntryUser, Speaker: "You", Text: text, Timestamp: turn.At, Pending: state}
}

// jumpToYou scrolls to the start of your previous or next message. Past
// your newest message it follows the live transcript again.
func (m *ChatModel) jumpToYou(back bool) {
	at := m.scrollOffset
	if m.Follow {
		at = m.scrollLimit
	}
	target := m.findUserRowTarget(at, back)
	if back && target < 0 && m.droppedSettledLines > 0 {
		target = m.findEarlierUserRowTarget()
	}
	switch {
	case target >= 0 && target < m.scrollLimit:
		m.Follow = false
		m.scrollOffset = target
	case !back || target >= 0:
		m.Follow = true
	}
	m.refreshViewportContent()
}

func (m *ChatModel) findUserRowTarget(at int, back bool) int {
	target := -1
	for _, row := range m.userRows {
		row += m.settledOffset
		if back && row < at {
			target = row
		}
		if !back && row > at {
			return row
		}
	}
	return target
}

func (m *ChatModel) findEarlierUserRowTarget() int {
	wasFollow := m.Follow
	if wasFollow {
		m.scrollOffset = m.scrollLimit
	}
	m.Follow = false
	m.rebuildSettledLines()
	target := m.findUserRowTarget(m.scrollOffset, true)
	if target < 0 {
		m.Follow = wasFollow
	}
	return target
}

// scrollBy moves through the complete rendered transcript, including live output.
func (m *ChatModel) scrollBy(rows int) {
	if rows < 0 {
		m.Follow = false
		if m.droppedSettledLines > 0 && m.scrollOffset+rows <= m.settledOffset {
			m.rebuildSettledLines()
		}
	} else if m.Follow {
		return
	}
	m.scrollOffset = max(0, m.scrollOffset+rows)
	maxScroll := m.refreshViewportContent()
	if rows > 0 && m.scrollOffset >= maxScroll {
		m.Follow = true
		m.refreshViewportContent()
	}
}

// loadOlder runs when you are scrolled to the top of the transcript: rows
// trimmed from the rendering come back from retained history first, then a
// page is asked of the daemon.
func (m *ChatModel) loadOlder() tea.Cmd {
	if m.Follow || m.scrollOffset > 0 || m.loadingOlder {
		return nil
	}
	if m.droppedSettledLines > 0 {
		m.rebuildSettledLines()
		m.refreshViewportContent()
		return nil
	}
	before, more := m.olderCursor()
	if !more {
		return nil
	}
	m.loadingOlder = true
	m.refreshViewportContent()
	client, id, generation := m.client, m.SessionID, m.Generation
	return func() tea.Msg {
		page, err := client.History(context.Background(), before, olderPageRows)
		return ChatOlderLoadedMsg{SessionID: id, Generation: generation, Page: page, Err: err}
	}
}

// showOlder puts a fetched page above what is shown without moving it.
func (m *ChatModel) showOlder(msg ChatOlderLoadedMsg) ChatModel {
	if msg.SessionID != m.SessionID || msg.Generation != m.Generation || !m.loadingOlder {
		return *m
	}
	m.loadingOlder = false
	if msg.Err != nil {
		m.AddError(fmt.Sprintf("Could not load earlier messages: %v", msg.Err))
		return *m
	}
	events := make([]daemon.StreamEvent, 0, len(msg.Page.Events))
	for _, event := range msg.Page.Events {
		if event.EntryID == "" || m.History.Find(event.EntryID) < 0 {
			events = append(events, event)
		}
	}
	older, tail := replayTranscript(events, m.AgentName)
	for i := range older {
		if Compact(older[i], m.Flags) {
			facts := factsOf(older[i])
			older[i].facts = &facts
		}
	}
	anchor := m.captureAnchor()
	if tail != nil {
		if inserted := m.joinOlderTurn(tail); inserted >= 0 {
			if anchor.entry >= inserted {
				anchor.entry++
			}
			if anchor.burst >= inserted {
				anchor.burst++
			}
		}
	}
	beforeLen := m.History.Len()
	m.History.Prepend(older)
	prepended := m.History.Len() - beforeLen
	anchor.entry += prepended
	anchor.burst += prepended
	m.olderBefore, m.olderMore = msg.Page.Before, msg.Page.More && msg.Page.Before > 0
	m.rebuildSettledLinesWith(anchor)
	m.refreshViewportContent()
	return *m
}

// The fetched page and the retained history can meet anywhere in a turn.
// Merge only that turn, leaving all later live timings and copy targets intact.
func (m *ChatModel) joinOlderTurn(older *openTurn) int {
	retained := m.History.Entries()
	tools := older.tools
	for i := range retained {
		e := &retained[i]
		switch {
		case e.Kind == EntryTool:
			tools++
		case e.Kind == EntryTurnEnd:
			e.ElapsedMs = max(e.ElapsedMs, e.Timestamp-older.start)
			e.Mood = outcome(e.Mood == moodFailed, e.Mood == moodStopped, e.ElapsedMs)
			e.Tools = max(e.Tools, tools)
			return -1
		case e.Kind == EntryUser && e.Source.FromPerson():
			return m.insertOlderSignoff(i, older)
		}
	}
	if current := m.transcript.turn; current != nil {
		current.start = min(older.start, current.start)
		current.last = max(older.last, current.last)
		current.answered = current.answered || older.answered
		current.tools = max(current.tools, tools)
	} else if m.Status.Idle {
		return m.insertOlderSignoff(m.History.Len(), older)
	} else {
		m.transcript.turn = older
	}
	return -1
}

func (m *ChatModel) insertOlderSignoff(at int, turn *openTurn) int {
	state := transcriptState{turn: turn}
	for _, end := range state.closeTurn(false) {
		m.History.insert(at, end)
		return at
	}
	return -1
}
