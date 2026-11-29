package cli

import (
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
