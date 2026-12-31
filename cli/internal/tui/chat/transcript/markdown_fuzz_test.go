package transcript

import (
	"bytes"
	"cmp"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/alecthomas/chroma/v3/lexers"
	"github.com/charmbracelet/x/ansi"
)

// FuzzRenderMarkdown fuzzes the TUI markdown renderer, streaming block growth,
// tab expansion, copyable wrap-mark annotation, selection extraction, and line
// wrapping across extreme widths, malformed UTF-8, escape sequences, math,
// tables, nested lists, and code fences.
func FuzzRenderMarkdown(f *testing.F) {
	f.Add("", 0, uint16(0))
	f.Add("", -10, uint16(0))
	f.Add("hello world", 1, uint16(5))
	f.Add("hello world", 2, uint16(6))
	f.Add("hello world", 80, uint16(3))
	f.Add("hello world", 512, uint16(11))
	f.Add("# Heading 1\n## Heading 2\n\nParagraph with **bold**, *italic*, `code`, and [link](https://example.com).", 24, uint16(20))
	f.Add("- item 1\n  - nested 1\n    - deep 1\n1. ordered\n   - mixed\n\n- [x] done\n- [ ] todo", 16, uint16(30))
	f.Add("| Col A | Col B | Col C |\n| --- | :---: | ---: |\n| 日本語テスト | 👨‍👩‍👧‍👦 | `code` |\n| longcellwithoutspaces1234567890 | a | b |", 20, uint16(40))
	f.Add("> quote\n> > nested quote\n> > ```go\n> > func main() {\n> > \tprintln(\"hi\")\n> > }\n> > ```\n\ntail line", 30, uint16(50))
	f.Add("\x1b[31mred\x1b[0m \x1b]8;;https://evil.test\x07click\x1b]8;;\x07 \x1b_Ga=d\x1b\\ \x1bPq#0\x1b\\ \x00\x07\x08\r\n\nnext", 20, uint16(15))
	f.Add("\xff\xfe\x80\xc0\xaf invalid utf8 ```\n\xff\n```\n\n\xfe", 10, uint16(12))
	f.Add("日本語の長い文章テスト中文表格对齐한국어텍스트", 1, uint16(9))
	f.Add("日本語の長い文章テスト中文表格对齐한국어텍스트", 3, uint16(12))
	f.Add("👨‍👩‍👧‍👦🇺🇸👍🏽🧪 e\u0301\tcol2\tcol3", 4, uint16(8))
	f.Add("inline $x^2 + y^2 = z^2$ and \\(\\alpha + \\beta\\) and $100 \\$200 $HOME\n\n$$\n\\frac{a+b}{c+d}\n$$\n\n\\[\n\\sum_{i=1}^n i\n\\]\n\nafter", 28, uint16(55))
	f.Add("$$\nunclosed display math\n\nstill inside", 20, uint16(18))
	f.Add("```go\nline1\n\nline2\n```\n\n~~~python\nprint(1)\n\nprint(2)\n~~~\n\n````\n```\n````\n\nafter", 24, uint16(35))
	f.Add("[ref]: https://example.com\n\nUse [ref] here.\n\n<!-- html comment\n\nacross blank -->\n\n<pre>\n\ninside pre\n</pre>", 32, uint16(25))
	f.Add("line1\r\n\r\nline2\r\n\r\nline3", 12, uint16(8))
	f.Add("---\n\n***\n\n___", 8, uint16(5))
	f.Add("\a0", 20, uint16(15))
	f.Add("\u200bhello", 10, uint16(3))
	f.Add("\xe1", 68, uint16(21))

	f.Fuzz(func(t *testing.T, text string, width int, splitPos uint16) {
		if len(text) > 4*1024 {
			return
		}
		if width > 512 {
			width = 512
		}

		// 1. expandTabs invariants.
		expanded := expandTabs(text)
		if strings.ContainsRune(expanded, '\t') {
			t.Fatalf("expandTabs retained tab in output for %q", text)
		}
		if !strings.ContainsRune(text, '\t') && expanded != text {
			t.Fatalf("expandTabs altered text without tabs")
		}
		if strings.Count(expanded, "\n") != strings.Count(text, "\n") {
			t.Fatalf("expandTabs changed newline count: got %d want %d", strings.Count(expanded, "\n"), strings.Count(text, "\n"))
		}

		// 2. RenderMarkdownAnsi determinism and cache consistency.
		whole := RenderMarkdownAnsi(text, width)
		again := RenderMarkdownAnsi(text, width)
		if whole != again {
			t.Fatalf("RenderMarkdownAnsi not deterministic for width=%d:\nfirst=%q\nsecond=%q", width, whole, again)
		}

		// 3. Streaming equivalence: stepwise growingMarkdown.grow must match
		// the whole rendering whenever both steps stay split.
		effWidth := cmp.Or(max(0, width), 80)
		cut := int(splitPos) % (len(text) + 1)
		var g growingMarkdown
		fin1, _, ok1 := g.grow(text[:cut], effWidth, false)
		if ok1 {
			fin2, open2, ok2 := g.grow(text, effWidth, true)
			if ok2 {
				var b strings.Builder
				for _, piece := range fin1 {
					b.WriteString(piece)
				}
				for _, piece := range fin2 {
					b.WriteString(piece)
				}
				b.WriteString(open2)
				if got := strings.Trim(b.String(), " \n"); got != whole {
					t.Fatalf("streaming render diverged at cut=%d width=%d:\ngot =%q\nwant=%q", cut, width, got, whole)
				}
			}
		}

		// 4. A live rendering, whose open block is cut into pieces, must match
		// renderGrowing at each step.
		live := growingMarkdown{split: true}
		var done strings.Builder
		for _, at := range []int{cut, len(text)} {
			finished, open, ok := live.grow(text[:at], effWidth, false)
			if !ok {
				break
			}
			for _, piece := range finished {
				done.WriteString(piece)
			}
			got := strings.Trim(done.String()+strings.Join(live.open.settled, "")+open, " \n")
			if want := renderGrowing(text[:at], width); got != want {
				t.Fatalf("live render diverged at %d of %d width=%d:\ngot =%q\nwant=%q", at, len(text), width, got, want)
			}
		}

		// 5. renderGrowing, renderCopyable, SelectedText, and HighlightSelection.
		copyable := renderCopyable(text, width)
		if strings.Count(copyable, "\n") != strings.Count(whole, "\n") {
			t.Fatalf("renderCopyable changed line count: got %d want %d", strings.Count(copyable, "\n"), strings.Count(whole, "\n"))
		}
		if utf8.ValidString(whole) && ansi.Strip(copyable) != ansi.Strip(whole) {
			t.Fatalf("renderCopyable altered stripped text for width=%d", width)
		}
		rows := strings.Split(copyable, "\n")
		sel := Selection{
			Anchor: Point{Row: 0, Col: 0},
			Head:   Point{Row: len(rows) - 1, Col: ansi.StringWidth(rows[len(rows)-1])},
		}
		_ = SelectedText(rows, sel)
		highlighted := HighlightSelection(rows, sel)
		if len(highlighted) != len(rows) {
			t.Fatalf("HighlightSelection changed row count: got %d want %d", len(highlighted), len(rows))
		}
		for i := range rows {
			if utf8.ValidString(rows[i]) && ansi.Strip(highlighted[i]) != ansi.Strip(rows[i]) {
				t.Fatalf("HighlightSelection altered stripped text on row %d:\ngot =%q\nwant=%q", i, ansi.Strip(highlighted[i]), ansi.Strip(rows[i]))
			}
		}

		// 6. WrapOrChunkLine on single lines from the rendered output.
		for i, line := range strings.Split(whole, "\n") {
			wrapped := WrapOrChunkLine(line, effWidth)
			if len(wrapped) == 0 {
				t.Fatalf("WrapOrChunkLine returned empty slice for row %d", i)
			}
			validAndNoTab := utf8.ValidString(line) && !strings.ContainsRune(ansi.Strip(line), '\t')
			for j, row := range wrapped {
				if strings.ContainsRune(row, '\n') {
					t.Fatalf("WrapOrChunkLine row %d.%d contains embedded newline: %q", i, j, row)
				}
				if effWidth >= 2 && validAndNoTab {
					if w := ansi.StringWidth(row); w > effWidth {
						t.Fatalf("WrapOrChunkLine row %d.%d width %d exceeds %d: %q (from %q)", i, j, w, effWidth, row, line)
					}
				}
			}
		}
	})
}

// FuzzMathAndBlockScan fuzzes math delimiter scanners, fence state transitions,
// and incremental top-level block boundary scanning.
func FuzzMathAndBlockScan(f *testing.F) {
	f.Add("$$x + y$$", ' ', uint16(4))
	f.Add("$$\nx + y\n$$", '\n', uint16(5))
	f.Add(`\[a + b\]`, ' ', uint16(3))
	f.Add(`\(a + b\)`, ' ', uint16(3))
	f.Add("$x$", ' ', uint16(1))
	f.Add("$x$", 'a', uint16(1))
	f.Add("$x$y", ' ', uint16(2))
	f.Add(`$a \$ b$`, ' ', uint16(4))
	f.Add(`$\`, ' ', uint16(1))
	f.Add("$ ", ' ', uint16(1))
	f.Add("$$", ' ', uint16(1))
	f.Add("para 1\n\npara 2\n\npara 3", ' ', uint16(8))
	f.Add("```go\n\nnot a split\n```\n\nsplit here", ' ', uint16(12))
	f.Add("~~~\n\ninside\n~~~~\n\nafter", ' ', uint16(10))
	f.Add("$$\n\nmath\n$$\n\nafter", ' ', uint16(7))
	f.Add("\\[\n\nmath\n\\]\n\nafter", ' ', uint16(7))
	f.Add("1. list\n\n2. continues\n\npara", ' ', uint16(11))
	f.Add("[ref]: url\n\npara", ' ', uint16(6))
	f.Add("<!-- comment\n\n-->\n\npara", ' ', uint16(10))
	f.Add("\xff\xfe$\xff$\n\n\x80", rune(utf8.RuneError), uint16(3))

	f.Fuzz(func(t *testing.T, text string, before rune, splitPos uint16) {
		if len(text) > 8*1024 {
			return
		}
		raw := []byte(text)

		// 1. scanInlineMath invariants.
		tex, length := scanInlineMath(raw, before)
		if length < 0 || length > len(raw) {
			t.Fatalf("scanInlineMath length=%d out of [0,%d]", length, len(raw))
		}
		if length > 0 {
			if tex == "" || strings.TrimSpace(tex) != tex {
				t.Fatalf("scanInlineMath returned empty or untrimmed tex %q for %q", tex, text)
			}
			if bytes.IndexByte(raw[:length], '\n') >= 0 {
				t.Fatalf("scanInlineMath crossed newline: %q", raw[:length])
			}
		} else if tex != "" {
			t.Fatalf("scanInlineMath returned non-empty tex %q with length 0", tex)
		}
		if bytes.HasPrefix(raw, []byte("$")) && !bytes.HasPrefix(raw, []byte("$$")) && wordRune(before) && length != 0 {
			t.Fatalf("scanInlineMath matched lone $ after word rune %q: %q", before, text)
		}

		// 2. openDisplayMath invariants.
		d, _, closed, ok := openDisplayMath(raw)
		if ok {
			if !d.display {
				t.Fatalf("openDisplayMath returned non-display delimiter %+v", d)
			}
			if !bytes.HasPrefix(raw, []byte(d.open)) {
				t.Fatalf("openDisplayMath matched %+v without prefix on %q", d, text)
			}
			if closed {
				_, after, found := bytes.Cut(raw[len(d.open):], []byte(d.close))
				if !found || strings.TrimSpace(string(after)) != "" {
					t.Fatalf("openDisplayMath reported closed with trailing content %q", after)
				}
			}
		}

		// 3. blockScan.seeks invariants and incremental equivalence.
		var single blockScan
		wholeStarts, wholeOK := single.seeks(text, 0, true)
		prev := 0
		for _, pos := range wholeStarts {
			if pos <= prev || pos >= len(text) {
				t.Fatalf("invalid block start %d (prev=%d len=%d) in %q", pos, prev, len(text), text)
			}
			if text[pos-1] != '\n' {
				t.Fatalf("block start %d does not follow newline in %q", pos, text)
			}
			prev = pos
		}

		cut := int(splitPos) % (len(text) + 1)
		var inc blockScan
		part1, ok1 := inc.seeks(text[:cut], 0, false)
		if !ok1 {
			if wholeOK {
				t.Fatalf("incremental scan rejected prefix at cut=%d but whole scan accepted %q", cut, text)
			}
			return
		}
		blockStart := 0
		if len(part1) > 0 {
			blockStart = part1[len(part1)-1]
		}
		part2, ok2 := inc.seeks(text, blockStart, true)
		if ok2 != wholeOK {
			t.Fatalf("incremental ok=%v != whole ok=%v at cut=%d for %q", ok2, wholeOK, cut, text)
		}
		if wholeOK {
			combined := append(slices.Clone(part1), part2...)
			if !slices.Equal(combined, wholeStarts) {
				t.Fatalf("incremental starts %v != whole starts %v at cut=%d for %q", combined, wholeStarts, cut, text)
			}
		}
	})
}

// FuzzHighlightLines fuzzes syntax highlighting and its per-chat line cache
// across multiple chroma lexers and arbitrary lines.
func FuzzHighlightLines(f *testing.F) {
	f.Add("package main\nfunc main() {\n\tfmt.Println(\"hi\")\n}", uint8(0))
	f.Add("{\"key\": [1, 2, true, null]}", uint8(1))
	f.Add("# heading\n```go\nx := 1\n```", uint8(2))
	f.Add("\x1b[31mred\x1b[0m\n\xff\xfe\x80\n\x00\x07", uint8(0))
	f.Add("", uint8(0))

	f.Fuzz(func(t *testing.T, text string, lexerIdx uint8) {
		if len(text) > 4*1024 {
			return
		}
		names := []string{"go", "json", "markdown"}
		lexer := lexers.Get(names[int(lexerIdx)%len(names)])
		lines := strings.Split(text, "\n")
		cache := &highlightCache{}
		first := highlightLines(lines, lexer, cache)
		if len(first) != len(lines) {
			t.Fatalf("highlightLines returned %d lines, want %d", len(first), len(lines))
		}
		for i, line := range first {
			if strings.ContainsRune(line, '\n') {
				t.Fatalf("highlightLines row %d contains embedded newline: %q", i, line)
			}
		}
		second := highlightLines(lines, lexer, cache)
		if !slices.Equal(first, second) {
			t.Fatalf("cached highlightLines output diverged")
		}
	})
}

// Everything in a list item stays under its text, whatever its marker.
func TestListItemsHangTheirBlocks(t *testing.T) {
	const reply = "1. first\n\n   more\n   - nested in it\n     - deeper\n\n10. tenth\n    ```\n    code\n    ```\n\n    after"
	const want = `1. first

   more
   • nested
     in it
     • deeper
2. tenth
   ┌─
   code
   └

   after`
	rows := strings.Split(ansi.Strip(RenderMarkdownAnsi(reply, 13)), "\n")
	for i, row := range rows {
		rows[i] = strings.TrimRight(row, " ")
	}
	if got := strings.Join(rows, "\n"); got != want {
		t.Errorf("got\n%s\nwant\n%s", got, want)
	}
}
