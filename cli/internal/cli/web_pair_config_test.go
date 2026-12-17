package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui/qr"
	"albedo/cli/internal/testutil/testwire"
)

// pairingDaemon answers the pairing routes from a fake daemon whose current
// relay is relay before a change and changed after one; an empty changed
// answers a change as stale (412). It records each request after the version
// probe.
func pairingDaemon(t *testing.T, relay, changed string, sent *[]string) Dependencies {
	t.Helper()
	return listingDaemon(t, map[string]any{"relay": relay, "relay_source": "saved", "measures_relay": false}, changed, sent)
}

// listingDaemon is pairingDaemon with the listing's relay fields given:
// relay, relay_source, and measures. A change saves the relay changed.
func listingDaemon(t *testing.T, fields map[string]any, changed string, sent *[]string) Dependencies {
	t.Helper()
	current := map[string]any{"browsers": []any{}, "enabled": true, "web_url": "https://app.albedo.sh"}
	maps.Copy(current, fields)
	relay, _ := current["relay"].(string)
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		body, _ := io.ReadAll(r.Body)
		*sent = append(*sent, strings.TrimSpace(r.Method+" "+r.URL.EscapedPath()+" "+string(body)))
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/server/iroh/browsers":
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("ETag", `"observed"`)
			listing, _ := json.Marshal(current)
			_, _ = w.Write(listing)
		case r.Method == http.MethodPatch && r.URL.Path == "/server/iroh":
			// A change is made from the addresses the command just read.
			if got := r.Header.Get("If-Match"); got != `"observed"` {
				t.Errorf("If-Match is %q, want the listing's ETag", got)
			}
			if changed == "" {
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(http.StatusPreconditionFailed)
				_, _ = w.Write([]byte(`{"type":"about:blank","title":"Precondition Failed","status":412,"detail":"stale","code":"precondition_failed"}`))
				return
			}
			var request map[string]any
			_ = json.Unmarshal(body, &request)
			if given, ok := request["web_url"].(string); ok {
				current["web_url"] = given
			} else if _, ok := request["web_url"]; ok {
				current["web_url"] = "https://app.albedo.sh"
			}
			current["relay"], current["relay_source"], current["measures_relay"] = changed, "saved", false
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("ETag", `"changed"`)
			addresses, _ := json.Marshal(map[string]any{"web_url": current["web_url"], "relay": changed, "relay_source": "saved"})
			_, _ = w.Write(addresses)
		case r.Method == http.MethodPost && r.URL.Path == "/server/iroh/invitations":
			// The daemon answers with the address the invitation opens, which
			// the command must use. This fake writes a given one in lowercase.
			var request map[string]any
			_ = json.Unmarshal(body, &request)
			webURL := "https://app.albedo.sh"
			if given, ok := request["web_url"].(string); ok {
				webURL = strings.ToLower(given)
			}
			invitation, _ := json.Marshal(fakeInvitation(relay, webURL))
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write(invitation)
		case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/server/iroh/browsers/"):
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return conn, nil }}}
}

// fakeInvitation is the invitation pairingDaemon answers with.
func fakeInvitation(relay, webURL string) map[string]any {
	return map[string]any{
		"code": strings.Repeat("A", 43), "endpoint_id": strings.Repeat("ab", 32), "relay": relay,
		"web_url": webURL, "expires_at": 2000000000, "name": "studio",
	}
}

func TestPairConfigSendsOnlyNamedAddressesAndResetsDefault(t *testing.T) {
	var sent []string
	deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
	var output bytes.Buffer
	args := []string{"pair", "config", "--url", "default", "--relay", "https://relay.example.org"}
	if err := Execute(t.Context(), args, deps, Streams{Out: &output, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"relay": "https://relay.example.org", "web_url": nil}
	if change := lastAddressChange(t, sent); !reflect.DeepEqual(change, want) {
		t.Fatalf("sent change %v, want %v", change, want)
	}
	// The command reports both addresses the daemon now uses.
	for _, address := range []string{"https://app.albedo.sh", "https://relay.example.org/"} {
		if !strings.Contains(output.String(), address) {
			t.Errorf("output %q does not show %s", output.String(), address)
		}
	}
}

// pair config says where the relay the next invitation uses came from, as
// the daemon's listing says, through the command itself. When the daemon
// says that invitation measures, there is no relay to name yet. With pairing
// off and an app paired, the daemon keeps the built-in relay instead.
func TestPairConfigShowsWhereTheRelayCameFrom(t *testing.T) {
	const relay = "https://euc1-1.relay.n0.iroh.link/"
	for _, test := range []struct {
		source             string
		disabled, measures bool
		relay              string
		origin             relayOrigin
	}{
		{source: "saved", relay: relay, origin: originSaved},
		{source: "environment", relay: relay, origin: originEnvironment},
		{source: "automatic", relay: relay, origin: originAutomatic},
		{source: "unchosen", relay: relay, origin: originBuiltIn},
		{source: "unchosen", disabled: true, relay: relay, origin: originBuiltIn},
		{source: "unchosen", disabled: true, measures: true, origin: originPending},
	} {
		var sent []string
		fields := map[string]any{"relay": relay, "relay_source": test.source, "measures_relay": test.measures, "enabled": !test.disabled}
		deps := listingDaemon(t, fields, relay, &sent)
		var stdout bytes.Buffer
		if err := Execute(t.Context(), []string{"pair", "config"}, deps, Streams{Out: &stdout, Err: io.Discard}); err != nil {
			t.Fatal(err)
		}
		line := relayLine(test.relay, test.origin)
		if !strings.HasSuffix(stdout.String(), " "+line+"\n") || !strings.Contains(line, string(test.origin)) {
			t.Errorf("%s (measures %v): printed %q, want %q", test.source, test.measures, stdout.String(), line)
		}
	}
}

// The relay warning tells the user to re-pair every app, so it must follow an
// actual change of relay, not every --relay.
func TestPairConfigWarnsOnlyWhenTheRelayChanges(t *testing.T) {
	for _, test := range []struct {
		name, before, after string
		warn                bool
	}{
		{name: "same relay", before: "https://relay.example.org/", after: "https://relay.example.org/"},
		{name: "new relay", before: "https://relay.example.org/", after: "https://other.example.org/", warn: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			var sent []string
			deps := pairingDaemon(t, test.before, test.after, &sent)
			var stderr bytes.Buffer
			args := []string{"pair", "config", "--relay", test.after}
			if err := Execute(t.Context(), args, deps, Streams{Out: io.Discard, Err: &stderr}); err != nil {
				t.Fatal(err)
			}
			if warned := stderr.Len() > 0; warned != test.warn {
				t.Fatalf("warned %v, want %v (sent %q)", warned, test.warn, sent)
			}
		})
	}
}

// A pairing id becomes a path segment: ".." would make DELETE
// /server/iroh/browsers/.. into DELETE /server/iroh, which disables
// pairing. Nothing but a full id may reach the daemon.
func TestPairCommandsSendOnlyFullPairingIDs(t *testing.T) {
	valid := strings.Repeat("0123456789abcdef", 4)
	for _, id := range []string{"..", ".", "", "../browsers", "%2e%2e", strings.ToUpper(valid), valid[1:], valid + "0", valid[:63] + "/"} {
		for _, args := range [][]string{{"pair", "revoke", id}, {"pair", "rename", id, "phone"}} {
			var sent []string
			deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
			if err := Execute(t.Context(), args, deps, Streams{Out: io.Discard, Err: io.Discard}); err == nil {
				t.Errorf("%q was accepted", args)
			}
			if len(sent) != 0 {
				t.Errorf("%q sent %q", args, sent)
			}
		}
	}
	var sent []string
	deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
	if err := Execute(t.Context(), []string{"pair", "revoke", valid}, deps, Streams{Out: io.Discard, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	if want := "DELETE /server/iroh/browsers/" + valid; len(sent) != 1 || sent[0] != want {
		t.Fatalf("sent %q, want %s", sent, want)
	}
}

// A change names only the fields given, so --url alone must not reset the
// relay, which would disconnect every paired app.
func TestPairConfigWithOnlyAURLLeavesTheRelay(t *testing.T) {
	var sent []string
	deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
	args := []string{"pair", "config", "--url", "https://albedo.example.org"}
	if err := Execute(t.Context(), args, deps, Streams{Out: io.Discard, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"web_url": "https://albedo.example.org"}
	if change := lastAddressChange(t, sent); !reflect.DeepEqual(change, want) {
		t.Fatalf("sent change %v, want %v", change, want)
	}
}

// lastAddressChange decodes the body of the last address change sent, which
// must exist.
func lastAddressChange(t *testing.T, sent []string) map[string]any {
	t.Helper()
	for _, req := range slices.Backward(sent) {
		if _, body, found := strings.Cut(req, "PATCH /server/iroh "); found {
			var change map[string]any
			if json.Unmarshal([]byte(body), &change) != nil {
				t.Fatalf("request %q is not a change", req)
			}
			return change
		}
	}
	t.Fatalf("no change was sent in %q", sent)
	return nil
}

// A change refused as stale was not made, so the command must fail rather
// than print addresses the daemon is not using.
func TestPairConfigFailsOnAStaleChange(t *testing.T) {
	var sent []string
	deps := pairingDaemon(t, "https://relay.example.org/", "", &sent)
	var stdout bytes.Buffer
	args := []string{"pair", "config", "--relay", "https://other.example.org"}
	if err := Execute(t.Context(), args, deps, Streams{Out: &stdout, Err: io.Discard}); err == nil {
		t.Fatalf("a stale change succeeded (sent %q)", sent)
	}
	if stdout.Len() != 0 {
		t.Fatalf("printed %q after a stale change", stdout.String())
	}
}

// An invitation is spent when the daemon creates it, so a web address no
// browser can open must be refused before the daemon is asked.
func TestPairRefusesAWebAddressPortOutOfRange(t *testing.T) {
	for _, address := range []string{"https://albedo.example.org:0", "https://albedo.example.org:65536", "http://127.0.0.1:99999"} {
		var sent []string
		deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
		if err := Execute(t.Context(), []string{"pair", "--url", address}, deps, Streams{Out: io.Discard, Err: io.Discard}); err == nil {
			t.Errorf("%s was accepted", address)
		}
		if len(sent) != 0 {
			t.Errorf("%s sent %q", address, sent)
		}
	}
	if _, err := invitationPage("https://albedo.example.org:65535"); err != nil {
		t.Fatalf("the highest port was refused: %v", err)
	}
}

// The daemon decides whether a web address for one invitation is usable, so
// --url goes to it, and the link opens the address the daemon answers with.
func TestPairSendsAWebAddressAndLinksTheOneTheDaemonReturns(t *testing.T) {
	var sent []string
	deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
	var stdout bytes.Buffer
	args := []string{"pair", "--url", "https://Albedo.Example.org/app"}
	if err := Execute(t.Context(), args, deps, Streams{Out: &stdout, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	if len(sent) != 1 {
		t.Fatalf("sent %q, want one invitation request", sent)
	}
	_, body, _ := strings.Cut(sent[0], "POST /server/iroh/invitations ")
	var request map[string]any
	if err := json.Unmarshal([]byte(body), &request); err != nil || request["web_url"] != "https://Albedo.Example.org/app" {
		t.Fatalf("sent %q, want the given web_url", sent[0])
	}
	page, _ := readInvitationLink(t, strings.TrimSpace(stdout.String()))
	if page != "https://albedo.example.org/app" {
		t.Fatalf("link opens %q, want the daemon's address", page)
	}
}

// albedo pair prints only the link, which carries the daemon's invitation. A
// blank --name is left out of the request rather than refused by the daemon.
func TestPairPrintsTheDaemonsInvitation(t *testing.T) {
	for _, test := range []struct {
		args []string
		name any
	}{
		{args: []string{"pair"}},
		{args: []string{"pair", "--name", ""}},
		{args: []string{"pair", "--name", "  "}},
		{args: []string{"pair", "--name", " phone "}, name: "phone"},
	} {
		var sent []string
		deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
		var stdout bytes.Buffer
		if err := Execute(t.Context(), test.args, deps, Streams{Out: &stdout, Err: io.Discard}); err != nil {
			t.Fatalf("%q: %v", test.args, err)
		}
		if len(sent) != 1 {
			t.Fatalf("%q sent %q, want one invitation request", test.args, sent)
		}
		_, body, _ := strings.Cut(sent[0], "POST /server/iroh/invitations ")
		var request map[string]any
		if err := json.Unmarshal([]byte(body), &request); err != nil {
			t.Fatalf("%q sent %q", test.args, sent[0])
		}
		if name, present := request["name"]; present != (test.name != nil) || name != test.name {
			t.Errorf("%q sent name %v, want %v", test.args, name, test.name)
		}
		want := fakeInvitation("https://relay.example.org/", "https://app.albedo.sh")
		page, got := readInvitationLink(t, strings.TrimSpace(stdout.String()))
		if page != want["web_url"] {
			t.Errorf("%q link opens %q", test.args, page)
		}
		for _, field := range []string{"code", "endpoint_id", "relay", "name"} {
			if got[field] != want[field] {
				t.Errorf("%q invitation %s is %v, want %v", test.args, field, got[field], want[field])
			}
		}
		if got["expires_at"] != int64(2000000000) {
			t.Errorf("%q invitation expires_at is %v", test.args, got["expires_at"])
		}
	}
}

// The QR code goes to stderr only when stdout is a terminal too: with stdout
// redirected, the reader takes the link from the file. Either way stdout is
// the one link line.
func TestPairDrawsTheQRCodeOnlyWhenBothStreamsAreTerminals(t *testing.T) {
	var stdoutTerminal, stderrTerminal bool
	var stdout, stderr bytes.Buffer
	original := isTerminal
	t.Cleanup(func() { isTerminal = original })
	isTerminal = func(output io.Writer) bool {
		switch output {
		case &stderr:
			return stderrTerminal
		case &stdout:
			return stdoutTerminal
		}
		return false
	}
	var links []string
	for _, streams := range [][2]bool{{false, false}, {false, true}, {true, false}, {true, true}} {
		stdoutTerminal, stderrTerminal = streams[0], streams[1]
		stdout.Reset()
		stderr.Reset()
		var sent []string
		deps := pairingDaemon(t, "https://relay.example.org/", "https://relay.example.org/", &sent)
		if err := Execute(t.Context(), []string{"pair"}, deps, Streams{Out: &stdout, Err: &stderr}); err != nil {
			t.Fatal(err)
		}
		if lines := strings.Split(strings.TrimSuffix(stdout.String(), "\n"), "\n"); len(lines) != 1 {
			t.Fatalf("terminals %v: stdout has %d lines", streams, len(lines))
		}
		page, _ := readInvitationLink(t, strings.TrimSpace(stdout.String()))
		links = append(links, page)
		code, err := qr.Encode(strings.TrimSpace(stdout.String()))
		if err != nil {
			t.Fatal(err)
		}
		want := stdoutTerminal && stderrTerminal
		if drawn := strings.Contains(stderr.String(), code.Render()); drawn != want {
			t.Errorf("terminals %v: QR code drawn %v", streams, drawn)
		}
	}
	for _, link := range links[1:] {
		if link != links[0] {
			t.Errorf("the link differs: %q and %q", links[0], link)
		}
	}
}

// The computer ID is what the user compares with the app before pairing, so a
// malformed one from the daemon must not be printed as an invitation.
func TestPairRefusesAMalformedComputerID(t *testing.T) {
	for _, id := range []string{"", strings.Repeat("A", 64), strings.Repeat("a", 63), strings.Repeat("a", 64) + "\n"} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/server" {
				_, _ = w.Write([]byte(testwire.Server))
				return
			}
			invitation, _ := json.Marshal(map[string]any{
				"code": strings.Repeat("A", 43), "endpoint_id": id, "relay": "https://relay.example.org/",
				"web_url": "https://app.albedo.sh", "expires_at": 2000000000,
			})
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write(invitation)
		}))
		t.Cleanup(server.Close)
		conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(conn.HTTPClient().CloseIdleConnections)
		deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return conn, nil }}}
		var stdout bytes.Buffer
		if err := Execute(t.Context(), []string{"pair"}, deps, Streams{Out: &stdout, Err: io.Discard}); err == nil {
			t.Errorf("endpoint id %q was accepted", id)
		}
		if stdout.Len() != 0 {
			t.Errorf("endpoint id %q printed %q", id, stdout.String())
		}
	}
}
