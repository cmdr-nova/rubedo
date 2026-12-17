package cli

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui/qr"
	"albedo/cli/internal/testutil/property"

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
