# Text a session with iMessage

Pair one Albedo session with one iMessage contact. Text the Photon account from
that contact in Messages. Albedo receives the text in the paired session and can
answer in the same conversation while the daemon is running.

The Nix package includes the Photon helper. When running directly from a
checkout outside the development shell, run `npm ci --prefix tools/photon` and
add the checkout's `tools/photon` directory to the daemon's `PATH`.

1. Get the iMessage server address and bearer token from your Photon account.
   Use the hosted gRPC server address in `host:port` form. See
   [Photon's iMessage setup](https://photon.codes/docs/advanced-kits/imessage/getting-started).
2. Choose a session with a working model provider. Run `albedo sessions --json`
   and copy its full session ID.
3. Set the following variables in the environment that starts the daemon. If a
   service manager runs Albedo, configure the variables on that service.

   | Variable                   | Value                                                                            |
   | -------------------------- | -------------------------------------------------------------------------------- |
   | `ALBEDO_PHOTON_SESSION_ID` | Full ID of the session that should receive your texts                            |
   | `ALBEDO_PHOTON_RECIPIENT`  | Your iMessage email address or E.164 phone number                                |
   | `ALBEDO_PHOTON_ADDRESS`    | Photon's server address, such as `imessage.example.com:443`                      |
   | `ALBEDO_PHOTON_TOKEN_FILE` | Absolute path to a file containing the bearer token, readable by the daemon user |

   You can supply the token directly as `PHOTON_TOKEN`. A configured token file
   takes precedence.

4. Set `enabled.photon` to `true` in the daemon's `extensions.json`. Keep it
   enabled for the paired session. Restart the daemon with the new environment.
   If you use outbound proxies, select the direct route for the `photon`
   service.
5. Send a new text from your paired address. The first connection skips existing
   history. Later connections catch up from the saved checkpoint using the
   events Photon still retains.

The pairing accepts plain text in direct iMessage conversations. Group chats,
outgoing messages and reactions do not start turns. See the
[Photon extension reference](../robot-docs/photon.md) for delivery and reply
handling.
