package daemon

import (
	"context"
	"io"
	"net/http"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

// invitationTimeout is how long InviteBrowser waits for the answer. The
// daemon answers within 33 seconds of the request's arrival: its invitation
// deadline, iroh.invitation_ms in apps/albedo/src/albedo/lifecycle/iroh.gleam,
// covers the web address check (5 s), measuring the relays (8 s), saving, and
// the helper's start (18 s), and the answer follows within a second.
const invitationTimeout = 35 * time.Second

// InviteBrowser creates an invitation, which replaces the open one. A non-nil
// webURL is the address this invitation opens in place of the saved one; the
// daemon refuses an unusable one before it replaces anything.
func InviteBrowser(ctx context.Context, conn *Connection, name *string, webURL *protocol.IrohWebURL) (protocol.IrohInvitation, error) {
	var invitation protocol.IrohInvitation
	err := executeMutation(ctx, conn, operation{
		Name: "invite a browser",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewCreatePairingInvitationRequestWithBody(base, "application/json", body)
		},
		Body:    protocol.IrohInviteRequest{Name: name, WebURL: webURL},
		Timeout: invitationTimeout,
	}, []int{http.StatusCreated}, func(data []byte, _ int) error {
		return decodeRequired(data, &invitation)
	})
	return invitation, err
}

// ListPairedBrowsers also returns the validator for the pairing addresses,
// which ConfigurePairing sends back.
func ListPairedBrowsers(ctx context.Context, conn *Connection) (protocol.IrohBrowsers, string, error) {
	var list protocol.IrohBrowsers
	var etag string
	err := executeRead(ctx, conn, operation{
		Name: "list paired apps", Policy: readRecovery, Validator: &etag,
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewListPairedBrowsersRequest(base)
		},
	}, func(data []byte) error { return decodeRequired(data, &list) })
	return list, etag, err
}

func RenameBrowser(ctx context.Context, conn *Connection, id, name string) error {
	return executeMutation(ctx, conn, operation{
		Name: "rename a pairing",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewRenamePairedBrowserRequestWithBody(base, id, "application/merge-patch+json", body)
		},
		Body: protocol.IrohRenameRequest{Name: name},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

func RevokeBrowser(ctx context.Context, conn *Connection, id string) error {
	return executeMutation(ctx, conn, operation{
		Name: "remove a paired browser",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewRevokePairedBrowserRequest(base, id)
		},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

func DisablePairing(ctx context.Context, conn *Connection) error {
	return executeMutation(ctx, conn, operation{
		Name: "disable pairing",
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewDisablePairingRequest(base)
		},
	}, []int{http.StatusNoContent}, func([]byte, int) error { return nil })
}

// ConfigurePairing saves the pairing addresses present in change. A cleared
// field restores that address's default. The daemon refuses the change when the
// addresses no longer match etag, the validator from ListPairedBrowsers.
func ConfigurePairing(ctx context.Context, conn *Connection, etag string, change protocol.IrohAddressPatch) (protocol.IrohAddresses, error) {
	var addresses protocol.IrohAddresses
	err := executeMutation(ctx, conn, operation{
		Name: "change the pairing addresses",
		BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewConfigurePairingRequestWithBody(base, &protocol.ConfigurePairingParams{IfMatch: etag}, "application/merge-patch+json", body)
		},
		Body: change,
	}, []int{http.StatusOK}, func(data []byte, _ int) error {
		return decodeRequired(data, &addresses)
	})
	return addresses, err
}
