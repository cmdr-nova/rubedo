package config

import (
	"context"
	"fmt"
	"net/url"
	"os/exec"
	"runtime"
	"strings"
)

// OpenBrowser opens an http or https URL in the system's default browser and
// ignores anything else. No shell reads it: cmd.exe would run whatever
// follows an & in a query.
func OpenBrowser(link string) {
	link, ok := browserLink(link)
	if !ok {
		return
	}
	if runtime.GOOS == "windows" {
		shellOpen(link)
		return
	}
	argv := browserCommand(runtime.GOOS, link)
	//nolint:gosec // G204: a fixed opener, given only an escaped http or https URL.
	cmd := exec.CommandContext(context.Background(), argv[0], argv[1:]...)
	if err := cmd.Start(); err == nil {
		go func() { _ = cmd.Wait() }()
	}
}

// browserCommand returns the program and arguments that open link on a
// system other than Windows, which opens it through ShellExecute instead.
func browserCommand(goos, link string) []string {
	if goos == "darwin" {
		return []string{"open", link}
	}
	return []string{"xdg-open", link}
}

// browserLink returns link as it is handed to the opener, with every byte
// url.Parse lets through that a URL may not hold, such as a space or a
// quote, percent-encoded. It refuses a link that does not parse, whose
// scheme is not http or https, or that names no host.
func browserLink(link string) (string, bool) {
	parsed, err := url.Parse(link)
	if err != nil {
		return "", false
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return "", false
	}
	if parsed.Host == "" {
		return "", false
	}
	return escaped(link), true
}

// escaped percent-encodes the bytes of link no URL holds as they are, which
// url.Parse lets through: space, non-ASCII bytes, and " < > \ ^ ` { | }.
func escaped(link string) string {
	var out strings.Builder
	for i := range len(link) {
		b := link[i]
		if b <= ' ' || b >= 0x7f || strings.IndexByte(`"<>\^`+"`{|}", b) >= 0 {
			fmt.Fprintf(&out, "%%%02X", b)
			continue
		}
		out.WriteByte(b)
	}
	return out.String()
}
