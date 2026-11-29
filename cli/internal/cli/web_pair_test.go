package cli

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/qr"
)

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

	fixture, err := os.ReadFile("testdata/invitation.txt")
	if err != nil {
		t.Fatal(err)
	}
	wantPage, want := decodeInvitationFixture(t, strings.TrimSpace(string(fixture)))
	gotPage, got := decodeInvitationFixture(t, link)
	if gotPage != wantPage {
		t.Fatalf("invitation page is %q, want %q", gotPage, wantPage)
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("invitation is %v, want the fixture's %v", got, want)
	}
}

func decodeInvitationFixture(t *testing.T, link string) (string, map[string]any) {
	t.Helper()
	page, fragment, found := strings.Cut(link, "#pair=")
	if !found {
		t.Fatal("missing invitation fragment")
	}
	data, err := base64.RawURLEncoding.DecodeString(fragment)
	if err != nil {
		t.Fatal(err)
	}
	var payload map[string]any
	if err := json.Unmarshal(data, &payload); err != nil {
		t.Fatal(err)
	}
	return page, payload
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
