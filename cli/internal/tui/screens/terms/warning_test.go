package terms

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func TestWarningSanitizesDynamicText(t *testing.T) {
	box := &Warning{
		title:   "\x1b[45mterms\x07",
		proceed: "accept",
		back:    "back",
		terms: daemon.Terms{
			About:      "\x1b]0;spoof\x07About\nline two",
			Headline:   "\x1b[2JHeadline\x07",
			Paragraphs: []string{"\x1b[45mPara one\nPara two\x07"},
		},
	}
	raw := strings.Join(box.View(80, 30), "\n")
	assertNoEscapes(t, "termsBox", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
	plain := ansi.Strip(raw)
	for _, want := range []string{"About", "line two", "Headline", "Para one", "Para two"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("termsBox missing %q:\n%s", want, plain)
		}
	}
}

func assertNoEscapes(t *testing.T, name, raw string, forbidden ...string) {
	t.Helper()
	for _, bad := range forbidden {
		if strings.Contains(raw, bad) {
			t.Fatalf("%s leaked %q in %q", name, bad, raw)
		}
	}
}
