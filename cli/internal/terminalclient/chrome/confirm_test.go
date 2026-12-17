package chrome

import (
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
)

func TestConfirmRenderFooterSanitizesPromptAndFailure(t *testing.T) {
	var confirm Confirm
	confirm.Ask(
		"delete",
		"t1",
		"\x1b[45mdelete\x07",
		"\x1b]0;spoof\x07Delete \x1b[45mitem\x1b[0m?\nSecond line\x07",
	)
	out := confirm.Footer(60, "\x1b[2Jserver\nerror\x07")
	for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07"} {
		if strings.Contains(out, bad) {
			t.Fatalf("Confirm.Footer leaked %q in %q", bad, out)
		}
	}
	plain := ansi.Strip(out)
	if !strings.Contains(plain, "Delete item?\n Second line") {
		t.Fatalf("Confirm.Footer did not preserve line break after sanitization:\n%s", plain)
	}
	if !strings.Contains(plain, "server error") {
		t.Fatalf("Confirm.Footer did not sanitize failure:\n%s", plain)
	}
}
