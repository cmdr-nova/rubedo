package cli

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"github.com/spf13/cobra"
)

func newPair(deps Dependencies) *cobra.Command {
	var pageURL, browserName string
	command := &cobra.Command{
		Use:   "pair",
		Short: "invite an app to connect to Albedo on this computer",
		Long: `Create a one-time invitation link that lets one app use Albedo on this computer.
The link expires after five minutes. Anyone using the paired app can read your
sessions and files and run commands here as your user, so open it only on a device
you trust. Creating an invitation also turns pairing back on after albedo pair disable.

The link opens Albedo's web client at https://app.albedo.sh. Run albedo pair config
to use a copy of the web client at another address, or pass --url for one invitation.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			// The daemon checks the address before it replaces the open
			// invitation. Refuse here only what no daemon would accept.
			var override *protocol.IrohWebURL
			if cmd.Flags().Changed("url") {
				if _, err := invitationPage(pageURL); err != nil {
					return err
				}
				override = &pageURL
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			// A blank name is left out, as the web form does, so the daemon
			// names the app itself.
			var grantName *string
			if name := strings.TrimSpace(browserName); name != "" {
				grantName = &name
			}
			invite, err := daemon.InviteBrowser(cmd.Context(), conn, grantName, override)
			if err != nil {
				return err
			}
			// The ID is what the user compares by eye with the app.
			if !hexID(invite.EndpointID) {
				return fmt.Errorf("the daemon returned an invalid computer ID %q", invite.EndpointID)
			}
			link, err := PairingLink(invite)
			if err != nil {
				return err
			}
			if _, writeErr := fmt.Fprintln(cmd.OutOrStdout(), link); writeErr != nil {
				return writeErr
			}
			name := "this computer"
			if invite.Name != nil {
				name = *invite.Name
			}
			stderr := cmd.ErrOrStderr()
			fmt.Fprintf(stderr, "\npairing invitation for %s\n", name)
			// Grouped in fours, as the web client shows it, to compare by eye.
			id := invite.EndpointID
			fmt.Fprintf(stderr, "  computer ID  %.4s %.4s %.4s\n", id, id[min(4, len(id)):], id[min(8, len(id)):])
			fmt.Fprintf(stderr, "  expires      %s\n\n", time.Unix(invite.ExpiresAt, 0).Local().Format("15:04 MST"))
			// Someone reading the link from a file or a pipe has no use for
			// a code drawn on the terminal, so draw it only when both
			// streams are terminals.
			code := ""
			if _, _, ok := terminalSize(cmd.OutOrStdout()); ok {
				code = terminalQR(stderr, link)
			}
			if code != "" {
				fmt.Fprint(stderr, code)
				fmt.Fprintln(stderr, "\nOpen the link in the app you want to pair, or scan the code with your phone.")
			} else {
				fmt.Fprintln(stderr, "Open the link in the app you want to pair.")
			}
			fmt.Fprintln(stderr, "Anyone with the link can pair, so keep it private.")
			fmt.Fprintln(stderr, "Check that the app shows the same computer ID before you pair.")
			return nil
		},
	}
	command.Flags().StringVar(&pageURL, "url", "", "web address this invitation opens, in place of the saved one")
	command.Flags().StringVar(&browserName, "name", "", "name to show for the app in albedo pair list")
	command.AddCommand(newPairList(deps), newPairConfig(deps), newPairRename(deps), newPairRevoke(deps), newPairDisable(deps))
	return command
}

func newPairConfig(deps Dependencies) *cobra.Command {
	var webURL, relay string
	command := &cobra.Command{
		Use:   "config",
		Short: "show or change where invitation links open and which relay paired apps use",
		Long: `Invitation links open Albedo's web client, and paired apps reach this computer
through a relay. This shows which web client and relay are in use. They only
need changing if you host your own: pass --url or --relay to save a different
one.

The word default clears the saved value. The web client goes back to the
built-in one. The relay goes back to the daemon's ALBEDO_IROH_RELAY setting if
it has one, and otherwise to the built-in relay.

A new relay disconnects paired apps. Each one needs a new invitation.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			var change protocol.IrohAddressPatch
			if cmd.Flags().Changed("url") {
				change.WebURL = addressChange[protocol.IrohWebURL](webURL)
			}
			if cmd.Flags().Changed("relay") {
				change.Relay = addressChange[protocol.IrohRelay](relay)
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			listing, etag, err := daemon.ListPairedBrowsers(cmd.Context(), conn)
			if err != nil {
				return err
			}
			addresses := protocol.IrohAddresses{WebURL: listing.WebURL, Relay: listing.Relay}
			if cmd.Flags().Changed("url") || cmd.Flags().Changed("relay") {
				if addresses, err = daemon.ConfigurePairing(cmd.Context(), conn, etag, change); err != nil {
					return err
				}
			}
			if _, err = fmt.Fprintf(cmd.OutOrStdout(), "invitation links open at  %s\npaired apps connect via   %s\n", addresses.WebURL, addresses.Relay); err != nil {
				return err
			}
			if addresses.Relay != listing.Relay {
				fmt.Fprintln(cmd.ErrOrStderr(), "Apps paired through another relay can no longer connect. Run albedo pair to invite them again.")
			}
			return nil
		},
	}
	command.Flags().StringVar(&webURL, "url", "", "address of the web client that invitation links open")
	command.Flags().StringVar(&relay, "relay", "", "HTTPS origin of the relay paired apps connect through")
	return command
}

// addressChange is the patch field for one address flag. The word default
// clears the saved value.
func addressChange[T ~string](value string) protocol.NullablePatchField[T] {
	if value == "default" {
		return protocol.ClearPatch[T]()
	}
	return protocol.SetNullablePatch(T(value))
}

// PairingLink is the invitation link for invite: its web address with the
// invitation in the fragment.
func PairingLink(invite protocol.IrohInvitation) (string, error) {
	page, err := invitationPage(invite.WebURL)
	if err != nil {
		return "", err
	}
	return invitationLink(*page, invite)
}

func invitationLink(page url.URL, invite protocol.IrohInvitation) (string, error) {
	payload, err := json.Marshal(struct {
		EndpointID string  `json:"endpoint_id"`
		Relay      string  `json:"relay"`
		Code       string  `json:"code"`
		Name       *string `json:"name,omitempty"`
		ExpiresAt  int64   `json:"expires_at,omitempty"`
		Version    int     `json:"v"`
	}{
		EndpointID: invite.EndpointID,
		Relay:      invite.Relay,
		Code:       invite.Code,
		Name:       invite.Name,
		ExpiresAt:  invite.ExpiresAt,
		Version:    1,
	})
	if err != nil {
		return "", err
	}
	page.Fragment = "pair=" + base64.RawURLEncoding.EncodeToString(payload)
	return page.String(), nil
}

// invitationPage reads a web address as a link base. Whether the address is
// one an invitation may open is the daemon's decision; this refuses only what
// cannot be a link base at all.
func invitationPage(value string) (*url.URL, error) {
	page, err := url.Parse(value)
	if err != nil || page.Hostname() == "" || page.User != nil || page.Fragment != "" {
		return nil, fmt.Errorf("the Albedo web address must be a full URL without a user name, password, or #fragment")
	}
	if text := page.Port(); text != "" {
		if port, err := strconv.Atoi(text); err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("the Albedo web address has port %s; use a port from 1 to 65535", text)
		}
	}
	return page, nil
}

func newPairList(deps Dependencies) *cobra.Command {
	command := &cobra.Command{
		Use:   "list",
		Short: "list apps paired with this computer",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			listing, _, err := daemon.ListPairedBrowsers(cmd.Context(), conn)
			if err != nil {
				return err
			}
			return writePairList(cmd.OutOrStdout(), listing)
		},
	}
	return command
}

// writePairList prints the paired apps, then whether pairing is off, which
// holds whether or not any app is paired.
func writePairList(out io.Writer, listing protocol.IrohBrowsers) error {
	if len(listing.Browsers) == 0 {
		if _, err := fmt.Fprintln(out, "No apps are paired with this computer yet. Run albedo pair to invite one."); err != nil {
			return err
		}
	}
	for _, browser := range listing.Browsers {
		stamp := func(seconds int64) string { return time.Unix(seconds, 0).Local().Format("Jan 2 15:04") }
		if _, err := fmt.Fprintf(out, "%s\n  id              %s\n  paired          %s\n  last connected  %s\n",
			browser.Name, browser.ID, stamp(browser.PairedAt), stamp(browser.LastConnectedAt)); err != nil {
			return err
		}
	}
	if !listing.Enabled {
		_, err := fmt.Fprintln(out, "\nPairing is off. Run albedo pair to turn it back on.")
		return err
	}
	return nil
}

func newPairRename(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "rename <id> <name>",
		Short: "rename a pairing",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := checkPairingID(args[0]); err != nil {
				return err
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			if err = daemon.RenameBrowser(cmd.Context(), conn, args[0], args[1]); err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Renamed pairing %s to %q.\n", args[0], args[1])
			return err
		},
	}
}

func newPairRevoke(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "revoke <id>",
		Short: "remove a pairing so the app can no longer connect",
		Long:  "Disconnect the app and remove its pairing. Work it already started keeps running. The app needs a new invitation to connect again.",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := checkPairingID(args[0]); err != nil {
				return err
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			if err = daemon.RevokeBrowser(cmd.Context(), conn, args[0]); err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Removed pairing %s. It needs a new invitation to connect again.\n", args[0])
			return err
		},
	}
}

// checkPairingID accepts only a full pairing id from albedo pair list. The id
// becomes a path segment, so anything else could name another operation.
func checkPairingID(id string) error {
	if !hexID(id) {
		return fmt.Errorf("%q is not a pairing id; copy the full id from albedo pair list", id)
	}
	return nil
}

// hexID reports whether id is 64 lowercase hex characters, the form of a
// pairing id and of an iroh endpoint id.
func hexID(id string) bool {
	return len(id) == 64 && strings.Trim(id, "0123456789abcdef") == ""
}

// errPairDisableNoDaemon is pair disable finding no running daemon to turn
// pairing off in.
var errPairDisableNoDaemon = errors.New("the daemon is stopped, and paired apps may connect again when it starts. Start it with albedo daemon, then run albedo pair disable again")

func newPairDisable(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "disable",
		Short: "turn pairing off for every paired app",
		Long:  "Turn pairing off: disconnect every paired app and cancel the open invitation. Paired apps stay on the list. Run albedo pair to create an invitation and turn pairing back on for all of them.",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := deps.Application.Existing(cmd.Context())
			if err != nil {
				return err
			}
			if conn == nil {
				return errPairDisableNoDaemon
			}
			if err = daemon.CheckAPI(conn); err != nil {
				return err
			}
			if err = daemon.DisablePairing(cmd.Context(), conn); err != nil {
				return err
			}
			_, err = fmt.Fprintln(cmd.OutOrStdout(), "Pairing is off. Paired apps stay on the list; run albedo pair to turn it back on.")
			return err
		},
	}
}
