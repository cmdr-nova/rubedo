package cli

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui/qr"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

// pairingInvitations is test/fixtures/pairing-invitations.json, which the
// browser binding's and the settings screen's tests read too.
type pairingInvitations struct {
	Limits struct {
		InvitationChars int   `json:"invitation_chars"`
		NameBytes       int   `json:"name_bytes"`
		ExpiresAt       int64 `json:"expires_at"`
	} `json:"limits"`
	Valid []struct {
		invitationFields

		About      string `json:"about"`
		Invitation string `json:"invitation"`
	} `json:"valid"`
	Unwritable []struct {
		About  string           `json:"about"`
		Fields invitationFields `json:"fields"`
		Reason string           `json:"reason"`
	} `json:"unwritable"`
}

type invitationFields struct {
	EndpointID string  `json:"endpoint_id"`
	Code       string  `json:"code"`
	Relay      string  `json:"relay"`
	Name       *string `json:"name"`
	ExpiresAt  int64   `json:"expires_at"`
}

func (fields invitationFields) invite() protocol.IrohInvitation {
	return protocol.IrohInvitation{
		EndpointID: fields.EndpointID, Code: fields.Code, Relay: fields.Relay,
		Name: fields.Name, ExpiresAt: fields.ExpiresAt,
	}
}

func readPairingInvitations(t *testing.T) pairingInvitations {
	t.Helper()
	data, err := os.ReadFile("../../../test/fixtures/pairing-invitations.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixture pairingInvitations
	if err := json.Unmarshal(data, &fixture); err != nil {
		t.Fatal(err)
	}
	if len(fixture.Valid) == 0 || len(fixture.Unwritable) == 0 {
		t.Fatal("the fixture has no cases")
	}
	return fixture
}

func refusedField(err error) string {
	if field, ok := errors.AsType[invitationFieldError](err); ok {
		return string(field)
	}
	return ""
}

func TestInvitationsAreWrittenAsTheSharedFixtureSays(t *testing.T) {
	fixture := readPairingInvitations(t)
	for _, test := range fixture.Valid {
		got, err := encodeInvitation(test.invite())
		if err != nil || got != test.Invitation {
			t.Errorf("%s: wrote %q, %v; want %q", test.About, got, err, test.Invitation)
		}
	}
	for _, test := range fixture.Unwritable {
		got, err := encodeInvitation(test.Fields.invite())
		if field := refusedField(err); field != test.Reason {
			t.Errorf("%s: wrote %q, refused %q; want %q refused", test.About, got, field, test.Reason)
		}
	}
	// Each limit counts bytes, so a two-byte character stands at the edge.
	// The relay's edge is where the invitation reaches the reader's length:
	// 72 bytes of other fields and the name, in base64 without padding.
	base := fixture.Valid[0].invite()
	limits := fixture.Limits
	relayBytes := limits.InvitationChars*3/4 - 72 - len(*base.Name)
	for _, test := range []struct {
		field string
		at    func(*protocol.IrohInvitation, int)
		limit int
	}{
		{"relay", func(invite *protocol.IrohInvitation, extra int) {
			invite.Relay = "https://" + strings.Repeat("é", (relayBytes-8)/2) + strings.Repeat("a", (relayBytes-8)%2+extra)
		}, relayBytes},
		{"name", func(invite *protocol.IrohInvitation, extra int) {
			name := strings.Repeat("é", limits.NameBytes/2) + strings.Repeat("a", limits.NameBytes%2+extra)
			invite.Name = &name
		}, limits.NameBytes},
		{"expires_at", func(invite *protocol.IrohInvitation, extra int) {
			invite.ExpiresAt = limits.ExpiresAt + int64(extra)
		}, int(limits.ExpiresAt)},
	} {
		for extra, want := range []string{"", test.field} {
			invite := base
			test.at(&invite, extra)
			if _, err := encodeInvitation(invite); refusedField(err) != want {
				t.Errorf("%s at %d over its limit %d: refused %q, want %q", test.field, extra, test.limit, refusedField(err), want)
			}
		}
	}
}

// Any invitation the daemon can issue is written, and reads back as its
// fields in the layout the browser binding expects.
func TestEveryIssuableInvitationIsWrittenInTheBindingsLayout(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		endpoint := rapid.SliceOfN(rapid.Byte(), 32, 32).Draw(t, "endpoint")
		code := rapid.SliceOfN(rapid.Byte(), 32, 32).Draw(t, "code")
		fields := invitationFields{
			EndpointID: hex.EncodeToString(endpoint),
			Code:       base64.RawURLEncoding.EncodeToString(code),
			Relay:      rapid.StringMatching(`https://[a-z0-9.-]{1,60}(:[0-9]{1,5})?/`).Draw(t, "relay"),
			ExpiresAt:  rapid.Int64Range(0, 1<<32-1).Draw(t, "expires at"),
		}
		if rapid.Bool().Draw(t, "named") {
			name := rapid.StringMatching(`[A-Za-z0-9-]{1,32}`).Draw(t, "name")
			fields.Name = &name
		}
		text, err := encodeInvitation(fields.invite())
		if err != nil {
			t.Fatal(err)
		}
		got := readInvitation(t, text)
		want := map[string]any{"endpoint_id": fields.EndpointID, "code": fields.Code, "relay": fields.Relay}
		if fields.Name != nil {
			want["name"] = *fields.Name
		}
		if fields.ExpiresAt != 0 {
			want["expires_at"] = fields.ExpiresAt
		}
		if len(got) != len(want) {
			t.Fatalf("read %v, want %v", got, want)
		}
		for key, value := range want {
			if got[key] != value {
				t.Fatalf("read %v, want %v", got, want)
			}
		}
	})
}

func TestInvitationFitsTerminalQR(t *testing.T) {
	page, err := invitationPage("https://app.albedo.sh")
	if err != nil {
		t.Fatal(err)
	}
	invitation := protocol.IrohInvitation{
		Code:       strings.Repeat("A", 43),
		EndpointID: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
		ExpiresAt:  2000000000,
		Relay:      "https://use1-1.relay.n0.iroh.link/",
	}
	name := "albedo-workstation-in-the-studio"
	invitation.Name = &name
	link, err := invitationLink(*page, invitation)
	if err != nil {
		t.Fatal(err)
	}
	code, err := qr.Encode(link)
	if err != nil {
		t.Fatalf("invitation for the default web address is too long at %d bytes: %v", len(link), err)
	}
	t.Logf("default invitation with a maximum-length name: %d bytes, %d QR modules per side", len(link), len(code))
}

// readInvitationLink splits a link into its page and its decoded invitation.
func readInvitationLink(t *testing.T, link string) (string, map[string]any) {
	t.Helper()
	page, fragment, found := strings.Cut(link, "#pair=")
	if !found {
		t.Fatal("missing invitation fragment")
	}
	return page, readInvitation(t, fragment)
}

// readInvitation decodes an invitation as the browser binding lays it out,
// leaving out a name or expiry the invitation does not carry.
func readInvitation(t interface {
	Helper()
	Fatal(...any)
	Fatalf(string, ...any)
}, text string,
) map[string]any {
	t.Helper()
	data, err := base64.RawURLEncoding.Strict().DecodeString(text)
	if err != nil {
		t.Fatal(err)
	}
	if len(data) < 1+32+32+4+2 || data[0] != invitationVersion {
		t.Fatalf("invitation %x is too short or of another version", data)
	}
	fields := map[string]any{
		"endpoint_id": hex.EncodeToString(data[1:33]),
		"code":        base64.RawURLEncoding.EncodeToString(data[33:65]),
	}
	if expiresAt := binary.BigEndian.Uint32(data[65:69]); expiresAt != 0 {
		fields["expires_at"] = int64(expiresAt)
	}
	relayEnd := 71 + int(binary.BigEndian.Uint16(data[69:71]))
	if relayEnd >= len(data) || relayEnd+1+int(data[relayEnd]) != len(data) {
		t.Fatalf("invitation %x has lengths that do not add up", data)
	}
	fields["relay"] = string(data[71:relayEnd])
	if name := data[relayEnd+1:]; len(name) > 0 {
		fields["name"] = string(name)
	}
	return fields
}

// Whether pairing is off matters most when no app is paired, so the listing
// says so for an empty list as for a full one: turning pairing off adds the
// same block after an unchanged list.
func TestPairListSaysPairingIsOffWithOrWithoutApps(t *testing.T) {
	apps := []protocol.IrohBrowser{{ID: strings.Repeat("a", 64), Name: "phone", PairedAt: 1, LastConnectedAt: 2}}
	var added []string
	for _, browsers := range [][]protocol.IrohBrowser{nil, apps} {
		render := func(enabled bool) string {
			var out bytes.Buffer
			if err := writePairList(&out, protocol.IrohBrowsers{Browsers: browsers, Enabled: enabled}); err != nil {
				t.Fatal(err)
			}
			return out.String()
		}
		on, off := render(true), render(false)
		if !strings.HasPrefix(off, on) || len(off) == len(on) {
			t.Fatalf("with %d apps, off %q does not extend on %q", len(browsers), off, on)
		}
		added = append(added, off[len(on):])
	}
	if added[0] != added[1] {
		t.Fatalf("pairing off adds %q without apps and %q with apps", added[0], added[1])
	}
}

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

func TestPairDisableReportsStoppedDaemonWithoutStartingIt(t *testing.T) {
	deps := Dependencies{
		Application: &app.Service{
			Connect: func(context.Context) (*daemon.Connection, error) {
				t.Fatal("pair disable tried to start the daemon")
				return nil, errors.New("unexpected launch")
			},
			Existing: func(context.Context) (*daemon.Connection, error) {
				return nil, nil //nolint:nilnil // Existing returns (nil, nil) when no daemon is running
			},
		},
	}
	err := Execute(t.Context(), []string{"pair", "disable"}, deps, Streams{Out: io.Discard, Err: io.Discard})
	if !errors.Is(err, errPairDisableNoDaemon) {
		t.Fatalf("pair disable returned %v for a stopped daemon", err)
	}
}
