package tui

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui/chrome"

	"github.com/charmbracelet/x/ansi"
)

func assertNoEscapes(t *testing.T, name, raw string, forbidden ...string) {
	t.Helper()
	for _, bad := range forbidden {
		if strings.Contains(raw, bad) {
			t.Fatalf("%s leaked %q in %q", name, bad, raw)
		}
	}
}

func TestCDQuestionAndChecklistSanitizeDynamicText(t *testing.T) {
	t.Run("cdQuestion unavailable and picks", func(t *testing.T) {
		q := newCDQuestion("a", "\x1b]0;evil\x07peer\x1b[45m:/repo", nil)
		q.checked(daemon.TransferPreflight{
			Available: false,
			Code:      daemon.TransferTargetOlder,
			Reason:    "\x1b[2Jbad\x07\nreason",
		}, nil)
		raw := strings.Join(q.view(80, 30), "\n")
		assertNoEscapes(t, "cdQuestion unavailable", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"peer:/repo", "bad", "reason"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("cdQuestion unavailable missing %q:\n%s", want, plain)
			}
		}

		qp := newCDQuestion("a", "vassago:/repo", nil)
		qp.checked(daemon.TransferPreflight{
			Available: true,
			RunsThere: []daemon.RunsThere{{
				SessionID:    "a",
				Name:         "\x1b[45mmain\x07",
				Model:        "\x1b[2Jclaude",
				Reason:       "\x1b]0;x\x07missing\nkey",
				Alternatives: []string{"\x1b[45mbedrock\x07"},
			}},
		}, nil)
		rawPicks := strings.Join(qp.view(80, 30), "\n")
		assertNoEscapes(t, "cdQuestion picks", rawPicks, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plainPicks := ansi.Strip(rawPicks)
		for _, want := range []string{"main  · claude", "missing", "key; run it there on", "bedrock"} {
			if !strings.Contains(plainPicks, want) {
				t.Fatalf("cdQuestion picks missing %q:\n%s", want, plainPicks)
			}
		}
	})

	t.Run("cdChecklist notes and bindings", func(t *testing.T) {
		q := newCDQuestion("a", "\x1b[45mvassago:/repo", nil)
		checklistShot(q, []daemon.MoveBinding{{
			Kind:   "\x1b[45mhook\x07",
			ID:     "h1",
			Label:  "\x1b]0;spoof\x07alerts\nline2",
			Detail: "\x1b[2Jdetail\x07",
			OldURL: "https://old/\x1b[45ma",
			NewURL: "https://new/\x1b[45mb",
			Status: "failed",
			Error:  "\x1b[45mdisarm\nfailed\x07",
		}})
		q.move.Lost = []string{"\x1b[45mrotate\nsecret\x07"}
		q.failure = "\x1b[2Jretry\nlater\x07"

		raw := strings.Join(q.view(90, 40), "\n")
		assertNoEscapes(t, "cdChecklist", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"vassago:/repo", "alerts", "line2", "rotate", "secret", "disarm", "failed", "retry", "later"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("cdChecklist missing %q:\n%s", want, plain)
			}
		}
	})
}

func TestAccountsSignOutFooterSanitizesWideAndNarrowPaths(t *testing.T) {
	m := NewLoginModel(&daemon.Connection{}, "", nil)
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

func TestTermsContextPageAndPersonaSanitizeDynamicText(t *testing.T) {
	t.Run("termsBox", func(t *testing.T) {
		box := &termsBox{
			title:   "\x1b[45mterms\x07",
			proceed: "accept",
			back:    "back",
			terms: daemon.Terms{
				About:      "\x1b]0;spoof\x07About\nline two",
				Headline:   "\x1b[2JHeadline\x07",
				Paragraphs: []string{"\x1b[45mPara one\nPara two\x07"},
			},
		}
		raw := strings.Join(box.view(80, 30), "\n")
		assertNoEscapes(t, "termsBox", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"About", "line two", "Headline", "Para one", "Para two"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("termsBox missing %q:\n%s", want, plain)
			}
		}
	})

	t.Run("wrapContextContent", func(t *testing.T) {
		lines := wrapContextContent("\x1b]0;evil\x07alpha\x1b[45m\x07\nbeta", 40)
		raw := strings.Join(lines, "\n")
		assertNoEscapes(t, "wrapContextContent", raw, "\x1b]0;", "\x1b[45m", "\x07")
		if raw != "alpha \nbeta" {
			t.Fatalf("wrapContextContent = %q, want %q", raw, "alpha \nbeta")
		}
	})

	t.Run("pageDetailBody", func(t *testing.T) {
		row := PageRow{
			ID:     "\x1b[45mj1",
			Badge:  "\x1b[2Jactive",
			Text:   "\x1b]0;spoof\x07job title",
			Detail: "\x1b[45mfirst\nsecond\x07\n\n```sh\n\x1b[2J\techo hi\n```",
		}
		raw := strings.Join(pageDetail(row, 60), "\n")
		assertNoEscapes(t, "pageDetail", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"job title", "active · #j1", "first\nsecond", "    echo hi"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("pageDetail missing %q:\n%s", want, plain)
			}
		}
	})

	t.Run("personaEntry detail", func(t *testing.T) {
		model := "\x1b[45mclaude\x07"
		effort := "\x1b[2Jhigh"
		entry := personaEntry(daemon.Persona{
			ID:          "\x1b[45mrev\x07",
			Name:        "\x1b]0;spoof\x07Reviewer\x1b[45m",
			Description: "\x1b[2JLine A\nLine B\x07",
			Model:       &model,
			Effort:      &effort,
			Revision:    2,
		})
		raw := strings.Join(entry.detail(60), "\n")
		assertNoEscapes(t, "personaEntry", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		// Trusted bold styling on the persona title must survive wrapping.
		if !strings.Contains(raw, chrome.DefaultStyles.Bold.Render("Reviewer")) {
			t.Fatalf("personaEntry lost Bold styling on title:\n%q", raw)
		}
		plain := ansi.Strip(raw)
		for _, want := range []string{"Reviewer", "ID: rev", "Model: claude", "Reasoning: high", "Line A\nLine B"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("personaEntry missing %q:\n%s", want, plain)
			}
		}
	})
}
