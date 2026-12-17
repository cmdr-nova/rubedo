package accounts

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

func TestAccountsSignOutFooterSanitizesWideAndNarrowPaths(t *testing.T) {
	m := New(&daemon.Connection{}, "", nil)
	m.Removing = removal{Kind: "account", ID: "a1", Label: "\x1b]0;spoof\x07work\x1b[45m@studio.io\x07"}
	m.confirm.Ask("sign out", "a1", "sign out", "\x1b[2JOther sessions keep running.\x07")
	m.Error = "\x1b[45mnetwork\nerror\x07"

	wide := m.signOutFooter(chrome.FooterLine, 120)
	assertNoEscapes(t, "signOutFooter wide", wide, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
	widePlain := ansi.Strip(wide)
	if !strings.Contains(widePlain, "Sign out work@studio.io ? Other sessions keep running.") {
		t.Fatalf("signOutFooter wide unexpected:\n%s", widePlain)
	}

	narrow := m.signOutFooter(chrome.FooterLine, 32)
	assertNoEscapes(t, "signOutFooter narrow", narrow, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
	narrowPlain := ansi.Strip(narrow)
	for _, want := range []string{"Sign out work@studio.io", "Other sessions", "network error"} {
		if !strings.Contains(narrowPlain, want) {
			t.Fatalf("signOutFooter narrow missing %q:\n%s", want, narrowPlain)
		}
	}

	m.confirm.Ask("sign out", "a1", "sign out", "Line one\nLine two")
	multi := ansi.Strip(m.signOutFooter(chrome.FooterLine, 120))
	if !strings.Contains(multi, " Line one\n Line two") {
		t.Fatalf("signOutFooter dropped intentional line break:\n%s", multi)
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
