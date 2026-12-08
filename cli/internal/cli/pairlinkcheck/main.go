// pairlinkcheck answers whether albedo pair builds an invitation link from a
// web address, for the pairing_addresses contract
// (robot-docs/testing.md#cross-language-contracts).
//
// It reads one batch per line on stdin, a JSON array of {"web_url"} cases, and
// writes one line per batch: for each case, {"link", "invitation"} when the
// link was built and Go reads it back as the page the address names with the
// invitation in its fragment, else {"error"} with the reason it was not. The
// contract then opens each link in browsers, whose parsers differ from Go's.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"strings"

	"albedo/cli/internal/cli"
	"albedo/cli/internal/daemon/protocol"
)

type answer struct {
	Link       string `json:"link,omitempty"`
	Invitation string `json:"invitation,omitempty"`
	Error      string `json:"error,omitempty"`
}

func check(webURL string) answer {
	link, err := cli.PairingLink(protocol.IrohInvitation{
		Code: strings.Repeat("A", 43), EndpointID: strings.Repeat("a", 64),
		Relay: "https://relay.example.org/", WebURL: webURL, ExpiresAt: 2000000000,
	})
	if err != nil {
		return answer{Error: err.Error()}
	}
	parsed, err := url.Parse(link)
	if err != nil {
		return answer{Error: err.Error()}
	}
	invitation, found := strings.CutPrefix(parsed.Fragment, "pair=")
	if !found {
		return answer{Error: fmt.Sprintf("link %q has fragment %q", link, parsed.Fragment)}
	}
	page, err := url.Parse(webURL)
	if err != nil {
		return answer{Error: err.Error()}
	}
	parsed.Fragment, parsed.RawFragment = "", ""
	if parsed.String() != page.String() {
		return answer{Error: fmt.Sprintf("link %q opens %q", link, parsed.String())}
	}
	return answer{Link: link, Invitation: invitation}
}

func main() {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 1<<16), 1<<26)
	out := bufio.NewWriter(os.Stdout)
	for scanner.Scan() {
		var batch []struct {
			WebURL string `json:"web_url"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &batch); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		answers := make([]answer, len(batch))
		for i, c := range batch {
			answers[i] = check(c.WebURL)
		}
		encoded, err := json.Marshal(answers)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		_, _ = out.Write(append(encoded, '\n'))
		_ = out.Flush()
	}
}
