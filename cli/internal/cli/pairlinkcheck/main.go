// pairlinkcheck answers whether albedo pair builds an invitation link from a
// web address, for the pairing_addresses contract
// (robot-docs/testing.md#cross-language-contracts).
//
// It reads one batch per line on stdin, a JSON array of {"web_url"} cases, and
// writes one line per batch: for each case, null when the link was built and
// reads back as the page the address names with the invitation in its fragment, else the
// reason it was not.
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

func check(webURL string) error {
	link, err := cli.PairingLink(protocol.IrohInvitation{
		Code: strings.Repeat("A", 43), EndpointID: strings.Repeat("a", 64),
		Relay: "https://relay.example.org/", WebURL: webURL, ExpiresAt: 2000000000,
	})
	if err != nil {
		return err
	}
	parsed, err := url.Parse(link)
	if err != nil {
		return err
	}
	if !strings.HasPrefix(parsed.Fragment, "pair=") {
		return fmt.Errorf("link %q has fragment %q", link, parsed.Fragment)
	}
	page, err := url.Parse(webURL)
	if err != nil {
		return err
	}
	parsed.Fragment, parsed.RawFragment = "", ""
	if parsed.String() != page.String() {
		return fmt.Errorf("link %q opens %q", link, parsed.String())
	}
	return nil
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
		answers := make([]*string, len(batch))
		for i, c := range batch {
			if err := check(c.WebURL); err != nil {
				reason := err.Error()
				answers[i] = &reason
			}
		}
		encoded, _ := json.Marshal(answers)
		_, _ = out.Write(append(encoded, '\n'))
		_ = out.Flush()
	}
}
