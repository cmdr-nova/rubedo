package config

import (
	"slices"
	"strings"
	"testing"
)

// An authorization URL always holds & between its parameters, which cmd.exe
// would read as the end of one command and the start of the next; the
// opener gets it as one argument, unchanged.
func TestBrowserCommandOpensWithoutAShell(t *testing.T) {
	t.Parallel()
	link := "https://auth.example/authorize?response_type=code&client_id=a&state=s"
	opened, ok := browserLink(link)
	if !ok || opened != link {
		t.Fatalf("browserLink(%q) = %q, %v; want it unchanged", link, opened, ok)
	}
	cases := []struct {
		goos string
		want []string
	}{
		{"darwin", []string{"open", link}},
		{"linux", []string{"xdg-open", link}},
		{"freebsd", []string{"xdg-open", link}},
	}
	for _, c := range cases {
		if got := browserCommand(c.goos, opened); !slices.Equal(got, c.want) {
			t.Errorf("browserCommand(%q) = %q; want %q", c.goos, got, c.want)
		}
	}
}

func TestBrowserCommandRefusesAnythingButHTTP(t *testing.T) {
	t.Parallel()
	for _, link := range []string{
		"file:///etc/passwd",
		"file://server/share/setup.exe",
		"ftp://auth.example/",
		"javascript:alert(1)",
		"data:text/html,x",
		"vbscript:msgbox",
		"ms-settings:",
		"-a Calculator",
		"https:///no-host",
		"//auth.example/authorize",
		"https://auth.example/a\tb",
		"",
	} {
		if opened, ok := browserLink(link); ok {
			t.Errorf("browserLink(%q) = %q; want a refusal", link, opened)
		}
	}
}

// url.Parse lets through bytes no URL may hold, such as a space or a quote,
// which a program that reparses its command line, as rundll32 does, splits
// or strips. The opener gets them percent-encoded, and a long link whole.
func TestBrowserLinkEscapesWhatAURLMayNotHold(t *testing.T) {
	t.Parallel()
	long := "https://auth.example/authorize?scope=" + strings.Repeat("a", 3000)
	cases := map[string]string{
		"https://auth.example/a b?q=1 2":   "https://auth.example/a%20b?q=1%202",
		`https://auth.example/a"b`:         "https://auth.example/a%22b",
		"https://auth.example/caf\u00e9":   "https://auth.example/caf%C3%A9",
		"https://auth.example/<x>{y}|^`\\": "https://auth.example/%3Cx%3E%7By%7D%7C%5E%60%5C",
		long:                               long,
	}
	for link, want := range cases {
		if got, ok := browserLink(link); !ok || got != want {
			t.Errorf("browserLink(%q) = %q, %v; want %q", link, got, ok, want)
		}
	}
}
