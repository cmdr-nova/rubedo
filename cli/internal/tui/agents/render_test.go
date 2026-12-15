package agents

import (
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

func TestAppendWrappedFieldSanitizesAndPreservesLineBreaks(t *testing.T) {
	rows := appendWrappedField(
		nil,
		"request",
		"\x1b]0;spoof\x07first\x1b[45m line\x07\nsecond line",
		60,
	)
	raw := strings.Join(rows, "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[45m", "\x07"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("appendWrappedField leaked %q in %q", bad, raw)
		}
	}
	plain := ansi.Strip(raw)
	if !strings.Contains(plain, "first line \nsecond line") {
		t.Fatalf("appendWrappedField dropped line break or content:\n%q", plain)
	}
}
