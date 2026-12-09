package tui

import (
	"strings"
	"unicode/utf8"
)

type skillMention struct {
	prefix     string
	start, end int
}

// skillMentionAt finds the $name the cursor is in or just after, where the
// daemon would read it as a skill mention. See
// packages/albedo_sdk/src/albedo_sdk/skills/mentions.gleam. Offsets count runes.
func skillMentionAt(input string, cursor int) (skillMention, bool) {
	chars := []rune(input)
	cursor = max(0, min(cursor, len(chars)))
	start := cursor
	for start > 0 && skillNameRune(chars[start-1]) {
		start--
	}
	if start == 0 || chars[start-1] != '$' {
		return skillMention{}, false
	}
	start--
	// A dollar attached to a word, a dollar or a backslash is not a mention.
	if start > 0 && (skillNameRune(chars[start-1]) || chars[start-1] == '$' || chars[start-1] == '\\') {
		return skillMention{}, false
	}
	if !skillMentionProse(string(chars[:start])) {
		return skillMention{}, false
	}
	end := cursor
	for end < len(chars) && skillNameRune(chars[end]) {
		end++
	}
	return skillMention{start: start, end: end, prefix: string(chars[start+1 : cursor])}, true
}

// SkillMentionAt reports the mention skillMentionAt finds as its rune offsets
// and typed prefix, for the cross-language skill_mentions contract
// (test/contract/skill_mentions_test.py).
func SkillMentionAt(input string, cursor int) (prefix string, start, end int, ok bool) {
	mention, ok := skillMentionAt(input, cursor)
	return mention.prefix, mention.start, mention.end, ok
}

func skillNameRune(char rune) bool {
	return char >= 'a' && char <= 'z' || char >= 'A' && char <= 'Z' || char >= '0' && char <= '9' || char == '-' || char == '_'
}

// skillMentionProse reports whether text following prefix is prose: outside
// fenced code, indented code and inline code spans.
func skillMentionProse(prefix string) bool {
	fence := ""
	ticks := 0
	indented := false
	lines := strings.Split(prefix, "\n")
	for index, line := range lines {
		content := strings.TrimLeft(line, " ")
		indented = len(line)-len(content) >= 4 || strings.HasPrefix(content, "\t")
		marks, info := "", ""
		if !indented {
			marks, info = fenceMarker(content)
		}
		if fence != "" {
			// The mention follows on the last line, so the daemon reads that
			// run with text after it: not a closing fence.
			if strings.HasPrefix(marks, fence[:1]) && len(marks) >= len(fence) && info == "" && index < len(lines)-1 {
				fence = ""
			}
			continue
		}
		if marks != "" && ticks == 0 {
			fence = marks
			continue
		}
		if indented {
			continue
		}
		ticks = scanInlineCodeTicks(line, ticks)
	}
	return fence == "" && ticks == 0 && !indented
}

func scanInlineCodeTicks(line string, ticks int) int {
	for i := 0; i < len(line); i++ {
		if line[i] == '\\' && ticks == 0 {
			i++
			continue
		}
		if line[i] != '`' {
			continue
		}
		size := 1
		for i+size < len(line) && line[i+size] == '`' {
			size++
		}
		switch ticks {
		case 0:
			ticks = size
		case size:
			ticks = 0
		}
		i += size - 1
	}
	return ticks
}

// fenceMarker returns a line's run of three or more backticks or tildes and
// the trimmed text after it, or empty strings when the line is not a fence.
func fenceMarker(content string) (marks, info string) {
	if content == "" || content[0] != '`' && content[0] != '~' {
		return "", ""
	}
	size := len(content) - len(strings.TrimLeft(content, content[:1]))
	if size < 3 {
		return "", ""
	}
	return content[:size], strings.TrimSpace(content[size:])
}

func (m *ChatModel) composerCursor() int {
	if m.TextArea.HasSelection() {
		return -1
	}
	lines := strings.Split(m.TextArea.Value(), "\n")
	cursor := m.TextArea.Column()
	for _, line := range lines[:min(m.TextArea.Line(), len(lines))] {
		cursor += utf8.RuneCountInString(line) + 1
	}
	return cursor
}

func (m *ChatModel) replaceComposer(text string, cursor int) {
	m.TextArea.SetValue(text)
	prefix := string([]rune(text)[:max(0, min(cursor, utf8.RuneCountInString(text)))])
	row := strings.Count(prefix, "\n")
	m.TextArea.MoveToBegin()
	for m.TextArea.Line() < row {
		m.TextArea.CursorDown()
	}
	column := prefix[strings.LastIndex(prefix, "\n")+1:]
	m.TextArea.SetCursorColumn(utf8.RuneCountInString(column))
}
