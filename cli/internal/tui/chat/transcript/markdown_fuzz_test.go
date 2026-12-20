package transcript

import (
	"bytes"
	"cmp"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/alecthomas/chroma/v2/lexers"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"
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

// The patched lexers package answers lookups out of an index instead of a
// registry that already holds every lexer, so each way of naming a lexer is
// pinned here: by name, by alias, by file name (and the suffix an editor
// leaves on one), by mime type, and by sniffing the text. chroma's own tests
// are not vendored, so nothing else would notice a lookup that stops working.
func TestChromaFindsLexersEveryWay(t *testing.T) {
	for _, name := range []string{"Go", "go", "golang", "EmacsLisp", "elisp", "markdown", "Markdown", "PHTML"} {
		if lexers.Get(name) == nil {
			t.Errorf("Get(%q) found no lexer", name)
		}
	}
	for file, want := range map[string]string{
		"x.go":      "Go",
		"x.go.bak":  "Go",
		"x.py":      "Python",
		"x.el":      "EmacsLisp",
		"Makefile":  "Makefile",
		"x.md":      "markdown",
		"x.toml":    "TOML",
		"x.unknown": "",
		"README":    "",
		"x.phtml":   "PHTML",
		"x.go~":     "Go",
	} {
		got := ""
		if lexer := lexers.Match(file); lexer != nil {
			got = lexer.Config().Name
		}
		if got != want {
			t.Errorf("Match(%q) = %q, want %q", file, got, want)
		}
	}
	if lexer := lexers.MatchMimeType("text/x-gosrc"); lexer == nil || lexer.Config().Name != "Go" {
		t.Errorf("MatchMimeType(text/x-gosrc) = %v", lexer)
	}
	if lexer := lexers.Analyse("package main\n\nimport \"fmt\"\n\nfunc main() { fmt.Println(1) }\n"); lexer == nil || lexer.Config().Name != "Go" {
		t.Errorf("Analyse(go source) = %v", lexer)
	}
	if !slices.Contains(lexers.Names(false), "Go") || !slices.Contains(lexers.Aliases(true), "golang") {
		t.Error("Names or Aliases lost the Go lexer")
	}
	// A Go file's registration replaces the lexer its XML file defines, and
	// the rules that come with it are the ones a code block is lexed with.
	if got := lexers.Get("Go").Config().Name; got != "Go" {
		t.Errorf("Get(Go) is %q", got)
	}
}

// Highlighting goes through chroma, and cli/third_party replaces it with a
// copy whose lexers and styles are built the first time one is asked for
// instead of all of them at init (see third_party/chroma.patch). A highlighted
// code block and a highlighted diff must not change: every language a reply
// names, and every file name a diff names, is rendered through the real path
// and compared against testdata/chroma_highlights.golden, taken from the
// stock module. Daemon E2E sees transcript bytes, not the escapes a code block
// carries.

// chromaCase is one thing a client highlights: a fenced code block, or the
// lines of a diff for a file.
type chromaCase struct {
	name string
	// fence is the language a reply's fence names; empty renders a fence with
	// no language, which glamour sniffs for.
	fence string
	code  string
}

var chromaFences = []chromaCase{
	{name: "go", fence: "go", code: "func main() {\n\tfmt.Println(\"hi\", 42) // note\n}"},
	{name: "golang alias", fence: "golang", code: "type thing struct { name string }"},
	{name: "python", fence: "python", code: "def f(x):\n    return f\"{x!r}\"  # note\n"},
	{name: "gleam", fence: "gleam", code: "pub fn main() { io.println(\"hi\") }"},
	{name: "rust", fence: "rust", code: "fn main() { let x: u8 = 1; }"},
	{name: "javascript", fence: "js", code: "const a = async () => await fetch('/x');"},
	{name: "typescript", fence: "ts", code: "let a: number = 1; // note"},
	{name: "shell", fence: "sh", code: "ps -o %cpu= -p $(pgrep -n albedo)"},
	{name: "json", fence: "json", code: `{"a": [1, 2.5, null]}`},
	{name: "yaml", fence: "yaml", code: "a: 1\nb: [x, y]"},
	{name: "toml", fence: "toml", code: "a = 1\n[b]\nc = \"d\""},
	{name: "markdown", fence: "md", code: "# heading\n\n- item **bold**"},
	{name: "html", fence: "html", code: "<p class=\"x\">hi</p>"},
	{name: "svelte", fence: "svelte", code: "<script>let a = 1;</script>\n<p>{a}</p>"},
	{name: "erb", fence: "erb", code: "<p><%= a %></p>"},
	{name: "emacs lisp", fence: "elisp", code: "(defun f (x) (message \"%s\" x))"},
	{name: "caddyfile", fence: "caddyfile", code: "example.com {\n\troot * /srv\n}"},
	{name: "diff", fence: "diff", code: "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b"},
	{name: "sql", fence: "sql", code: "SELECT `a` FROM [b] WHERE c = 'd';"},
	{name: "unknown language", fence: "notalanguage", code: "some text here"},
	{name: "no language", fence: "", code: "package main\n\nfunc main() {}"},
	{name: "no language, prose", fence: "", code: "just some words, nothing to sniff"},
}

// chromaDiffFiles are file names a transcript highlights a diff by: the
// patterns chroma matches on, and the names no lexer claims.
var chromaDiffFiles = []string{"x.go", "x.py", "x.gleam", "x.rs", "x.ts", "main.c", "x.rb", "Makefile", "x.toml", "x.el", "x.md", "x.html", "README", "x.unknown", "Dockerfile"}

var chromaDiffLines = []string{
	"func main() {\n\tx := \"a string\" // note\n\treturn 42\n}",
	"# comment\nkey = \"value\"\nkey2: 1",
}

// TestChromaHighlightsLikeStock renders every case and compares it against the
// golden. Set ALBEDO_WRITE_GOLDEN=1 to rewrite it; the golden in the tree was
// written by running this against the stock module:
//
//	go -C cli test -modfile=<a copy of go.mod without the chroma replace> \
//	  ./internal/tui -run TestChromaHighlightsLikeStock -count=1
func TestChromaHighlightsLikeStock(t *testing.T) {
	if os.Getenv("ALBEDO_WRITE_GOLDEN") != "" {
		if err := os.MkdirAll("testdata", 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile("testdata/chroma_highlights.golden", []byte(strings.Join(chromaRender(t), "\n")+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		return
	}
	golden, err := os.ReadFile("testdata/chroma_highlights.golden")
	if err != nil {
		t.Fatal(err)
	}
	want := strings.Split(strings.TrimSuffix(string(golden), "\n"), "\n")
	got := chromaRender(t)
	if len(got) != len(want) {
		t.Fatalf("golden has %d cases, this renders %d", len(want), len(got))
	}
	for i, line := range got {
		if line != want[i] {
			quotedWant, err := strconv.Unquote(want[i])
			if err != nil {
				t.Fatalf("case %d: golden line %q: %v", i, want[i], err)
			}
			quotedGot, _ := strconv.Unquote(line)
			t.Fatalf("case %d changed\n got: %q\nwant: %q", i, quotedGot, quotedWant)
		}
	}
}

// chromaRender is one quoted line per case: a code block rendered at 80
// columns, or the lines of a diff highlighted for a file.
func chromaRender(t *testing.T) []string {
	t.Helper()
	before, styles := chrome.CurrentInk, chrome.DefaultStyles
	t.Cleanup(func() { chrome.UseInk(before); chrome.DefaultStyles = styles })
	var out []string
	render := func(section, text string) {
		out = append(out, strconv.Quote(section+"\x00"+text))
	}
	for _, palette := range []bool{false, true} {
		if palette {
			chrome.UseInk(tuishots.TestInk(t))
		}
		for _, c := range chromaFences {
			fence := "```"
			if c.fence != "" {
				fence += c.fence
			}
			doc := fence + "\n" + c.code + "\n```\n"
			render("fence/"+c.name, RenderMarkdownAnsi(doc, 80))
		}
		for _, file := range chromaDiffFiles {
			for _, diff := range chromaDiffLines {
				render("diff/"+file, strings.Join(highlightLines(strings.Split(diff, "\n"), lexerFor(file), nil), "\n"))
			}
		}
	}
	return out
}
