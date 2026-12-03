# Photon iMessage (`albedo_ext_photon`)

`"photon"` ([`albedo_ext_photon.gleam`](src/albedo_ext_photon.gleam), off by
default) connects an existing session to direct iMessage texts through Photon.
See the [Photon user guide](guide.md), [Discord](../discord/README.md), and
[outbound routes](../../robot-docs/network.md).

- **Requires**: `[]`
- **Uses**: `capability.Selection`, `capability.Inbox`,
  `capability.Correspondence`
- **Tables**: `photon_checkpoints`, `photon_messages`, `photon_outbox`,
  `photon_pending_reads`, `photon_reactions`, `photon_replies`, `photon_sends`
- **Plugins**: `StartupPlugin` (`StartedTool`, `status.plugin`,
  `StartedManaged`), `SettingsPlugin`, `ExternalAnswerPlugin`, `TransferPlugin`,
  `CleanPlugin`

[`manager.gleam`](src/albedo_ext_photon/manager.gleam) owns the helper process,
selection checks, and direct network route enforcement.

## Pairing and readiness

The extension declares a read-only pairing `Info` field and an editable
`photon.replyStyle` setting (`message` default, or `thread`). The manager reads
that style when sending queued automatic answers, while explicit replies keep
their own `thread` flag.

[`spectrum.mjs`](../../tools/photon/spectrum.mjs) writes `photon.json` inside
the Albedo home. [`config.gleam`](src/albedo_ext_photon/config.gleam) reads
session, project, and E.164 contact fields with the same non-empty validation so
the helper ignores partial files instead of crashing. The helper exchanges
project credentials for renewable iMessage credentials.
[`status.gleam`](src/albedo_ext_photon/status.gleam) reports ready after the
helper finishes its first replay and the daemon acknowledges the checkpoint.

To connect an existing Advanced iMessage server:

1. Omit `photon.json`.
2. Set `ALBEDO_PHOTON_SESSION_ID`, `ALBEDO_PHOTON_ADDRESS` (`host:port`),
   `ALBEDO_PHOTON_RECIPIENT` (email or E.164), and either
   `ALBEDO_PHOTON_TOKEN_FILE` or `PHOTON_TOKEN`.
3. Enable `"photon"` globally and on the session, then restart the daemon.

Outside Nix, install `npm ci --prefix tools/photon`, add `tools/photon` to
`PATH`, and provide Pillow plus `pillow-heif` for Linux HEIC conversion
(packaged helpers bundle them).

## Receive a text

The [`albedo-photon`](../../tools/photon/albedo-photon) helper connects over TLS
and resolves the recipient's direct chat.
[`bridge.mjs`](../../tools/photon/bridge.mjs) polls Photon's ordered event log,
using the first replay to establish the starting sequence and subsequent replays
to admit incoming texts from the paired sender and chat.

[`ledger.gleam`](src/albedo_ext_photon/ledger.gleam) posts each event to the
[inbox](../../robot-docs/inbox.md) and advances the checkpoint in one
transaction. Replayed deliveries deduplicate by inbox keys containing the
message GUID. Photon marks the whole chat read, so the manager waits for inbox
delivery of the newest accepted text before sending a `read` chat action.

Incoming primary photos stream over TLS, waiting briefly for pending transfers
because checkpoint advancement does not retry omitted attachments. Live Photo
motion tracks are skipped. On Linux, HEIF containers convert via
[`normalize-heic.py`](../../tools/photon/normalize-heic.py) up to 2,000 pixels
on the longest edge within per-image and message byte caps. Failed transfers or
conversions attach a note instead of silent omission.

## Chat actions and typing

Chat actions (`read` and `typing`) are best-effort FIFO commands
(`{"op": "action", "action": name, ...}`) with no response, no reply
reservation, and no ledger row. Failures log only the action name. On helper
stdin close, queued actions flush before closing Photon.

`StartedManaged` forwards only `TurnStarted` and `TurnEnded` signals to the
manager, ignoring non-Photon events and unpaired sessions. Evaluated on turn
events and every 1.5 seconds, typing turns on when either condition holds:

- An incoming iMessage turn runs with no sent reply (an explicit `photon.reply`
  turns typing off unless an automatic answer is still pending).
- Any automatic answer for the pairing sits in `photon_outbox` or is sending.

Otherwise, typing clears on failures, cancellations, quiet exits, helper
restarts, or before stopping a helper that last set typing on. While
disconnected, nothing changes Photon's state.

## Reply in Messages

On successful completion of an incoming iMessage turn, `ExternalAnswerPlugin`
queues the visible final answer in the turn-completion transaction, drained once
the helper is ready. Ordinary UI and scheduled turns do not auto-send to
iMessage. [`markdown.mjs`](../../tools/photon/markdown.mjs) converts inline
bold, italic, and strikethrough to native formatting while preserving code.

Python bindings use the `photon` route in
[`albedo_ext_photon.gleam`](src/albedo_ext_photon.gleam):

- `await photon.reply(message_ref, text, thread=False)` reserves one reply per
  incoming message, shared with automatic answers. Identical retries return the
  stored receipt, different text is refused, definite authentication or input
  errors release the reservation, and uncertain sends retain it to prevent
  duplicates.
- `await photon.send(text, key=None)` reserves an outbound send in
  `photon_sends` for unsolicited or scheduled texts. Non-empty `key` values make
  retries idempotent even offline.
- `await photon.react(message_ref, emoji)` sends a Tapback (single grapheme, at
  most 64 bytes), rate-limited in `photon_reactions` to one attempt per message
  and one per minute per chat.

Failures raise `PhotonError`. Incoming messages are external conversation.

## Session moves

[`transfer.gleam`](src/albedo_ext_photon/transfer.gleam) leaves pairing,
checkpoints, send and reply receipts, and reaction reservations on the source
daemon, stops its helper, and refuses new source inputs and reservations. Pair
the target daemon explicitly to start a new checkpoint.
