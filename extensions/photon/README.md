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
  `StartedManaged`), `SettingsPlugin`, `ExternalAnswerPlugin`, `TransferPlugin`

Every table references `sessions(id)` with `ON DELETE CASCADE`, so session
deletion removes its rows without a `CleanPlugin`.

[`manager.gleam`](src/albedo_ext_photon/manager.gleam) owns the helper process
(under a supervisor with `restart_tolerance(intensity: 10, period: 60)`),
`selection.deliverable` checks, and direct network route enforcement.

## Pairing and readiness

The extension declares a read-only pairing `Info` field and an editable
`photon.replyStyle` setting (`message` default, or `thread`). The manager caches
pairing config, `selection.deliverable` permission, and `photon.replyStyle` on
each `Tick` so incoming lines and `Lookup` queries avoid disk reads and SQLite
queries, disconnecting and resetting crash backoff when the pairing or config
changes or delivery is revoked.

The pairing a helper serves is published in SQLite. When the manager reads a
pairing that differs from the one it last published, it calls
`ledger.publish_pairing`, which stores the pairing in `photon_pairing` and bumps
its generation, and starts each helper under the generation it published. Every
`event` line rereads `photon.json` first, so a re-pairing found then is
published before the event is recorded. `ledger.receive_event` and
`ledger.claim_queued` check, inside their writer transactions, that the helper's
generation is still the published one. A re-pairing published before the
transaction refuses the event or claim and records nothing; one published after
it waits for the writer. The manager acknowledges an event only when it was
recorded. After a refusal it disconnects instead, leaving the event
unacknowledged and the old pairing's cursor unchanged. When an automatic reply's
sender exits, the manager rereads the pairing before it drains the next one, and
a helper started under an older generation sends nothing. The reread takes no
settings lock: `photon setup` replaces `photon.json` with one rename and never
takes the daemon's lock, so the read sees one whole pairing. `photon_pairing`
stays on the source daemon when a session moves.

Because `Tick` does not pre-gate on `enabled_by_default("photon")`, a
per-session opt-in runs Photon even when `"photon"` is disabled globally.

[The Go CLI](../../cli/internal/cli/photon.go) writes `photon.json` inside the
Albedo home. [`config.gleam`](src/albedo_ext_photon/config.gleam) acquires
`settings_store.lock` (reentrant with settings `Info` callbacks), inspects
`photon.json` with `albedo_file/info.read_link`, and requires a regular file at
most 65,536 bytes with no group or world access bits (`mode & 0o077 == 0`). Only
a missing file (`info.Missing`) falls back to legacy environment variables;
unreadable paths, symlinks, directories, oversized files, or permissive modes
return no pairing without falling back to the environment. The module validates
session, project, and E.164 contact fields with the same checks as the helper so
partial or refused files never enter a restart loop. The helper exchanges
project credentials for renewable iMessage credentials.
[`status.gleam`](src/albedo_ext_photon/status.gleam) reports ready after the
helper finishes its first replay and the daemon acknowledges the checkpoint.

The manager monitors the helper reader PID alongside `"exited"` lines so dead
helpers transition promptly, stops helpers cleanly via `helper_port.close` when
disconnecting or stopping, and restarts failed helpers with exponential backoff
(doubling from 1s up to 60s via `albedo_clock.delay_ms`, reset on `"ready"` or
pairing/config change).

To connect an existing Advanced iMessage server:

1. Omit `photon.json`.
2. Set `ALBEDO_PHOTON_SESSION_ID`, `ALBEDO_PHOTON_ADDRESS` (`host:port`),
   `ALBEDO_PHOTON_RECIPIENT` (email or E.164), and either
   `ALBEDO_PHOTON_TOKEN_FILE` or `PHOTON_TOKEN`.
3. Enable `"photon"` globally or on the session, then restart the daemon.

Source installations set `ALBEDO_PHOTON_DEPS` to the private directory
containing the locked Python project's `photon` dependency group.

## Receive a text

The [Python](../../python/runtime/services/albedo_photon.py) helper connects
over TLS and resolves the recipient's direct chat.
[session.py](../../python/runtime/services/photon/session.py) polls Photon's
ordered event log, using the first replay to establish the starting sequence and
subsequent replays to admit incoming texts from the paired sender and chat.

Messages can split one send into an Apple URL balloon followed by its caption.
The helper holds a URL balloon through the next replay poll (normally two
seconds). If the next incoming message references that balloon in Apple's raw
reply field, was created within one second, and is outside a reply thread, the
helper posts the URL and caption together under the caption's GUID. A standalone
link keeps its own GUID. The durable checkpoint stays behind the held link until
delivery, so a helper restart can replay both parts.

The manager's `start` command sends the helper the daemon's limits, so the
helper follows them rather than copies:

- `frame`: the longest output line the daemon reads
  (`helper_port.max_line_bytes`, 16 MiB). It drops a longer line unread, and
  replay would wait for that event's acknowledgement.
- `text`: the longest text the ledger admits whole (`ledger.max_text_bytes`),
  below the inbox's 1 MiB body limit (`input.max_body_bytes`) by room for the
  body's prefix and the ledger's notes.
- `guid`: the longest message GUID the ledger admits (`ledger.max_guid_bytes`,
  256 bytes). Photon's GUIDs are far shorter. The bound keeps the GUID in a
  body's `iMessage [guid]:` prefix from crowding out the notes after it.

`event_frame` in [content.py](../../python/runtime/services/photon/content.py)
keeps every event line within `frame`. Text over `text` loses its end. A frame
still too long then drops its images, and the end of its text if it must. Each
loss adds a note before the text, as do attachment notes and the ledger's note
for an image that did not decode, so no cut at the end of the text removes them.
A message whose GUID is over `guid` or is not well-formed Unicode, or whose
smallest cut still exceeds `frame`, is sent as a `lost` event of a few dozen
bytes. The ledger records a `Lost` event, and a GUID over the bound that reaches
it anyway, as the `ledger.lost` note under a key built from the event's
sequence. Replay keeps the sequence, so a replayed loss posts no second note,
and the key names no GUID, so no reply or Tapback can address it. Either way the
event is acknowledged and replay continues.

Each acknowledgement has a five-minute deadline starting before the helper emits
the frame. On expiry the helper exits. The daemon restarts it and replays from
its checkpoint, where inbox keys deduplicate what was already recorded.

[`ledger.gleam`](src/albedo_ext_photon/ledger.gleam) gates event intake and
outbound reservations on `selection.deliverable_in` inside `require_active`,
which reads the published global default inside the transaction, posting each
event to the [inbox](../../robot-docs/inbox.md) and advancing the checkpoint in
one transaction. Replayed deliveries deduplicate by inbox keys containing the
message GUID. Photon marks the whole chat read, so the manager waits for inbox
delivery of the newest accepted text before sending a `read` chat action.

Incoming primary photos stream over TLS, waiting briefly for pending transfers
because checkpoint advancement does not retry omitted attachments. Live Photo
motion tracks are skipped.
[The helper](../../python/runtime/services/photon/content.py) applies camera
orientation and converts photos to JPEG, up to 2,000 pixels on the longest edge,
within the per-image and message byte caps. Failed transfers or conversions
attach a note instead of silent omission.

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
the helper is ready. The manager runs each automatic reply send in an unlinked,
monitored worker guarded by `albedo_protect.attempt` so sender failures clear
`sender` state without crashing the manager actor. Ordinary UI and scheduled
turns do not auto-send to iMessage.
[The formatter](../../python/runtime/services/photon/content.py) converts inline
bold, italic, and strikethrough to native formatting while preserving code.

Python bindings use the `photon` route in
[`albedo_ext_photon.gleam`](src/albedo_ext_photon.gleam):

- `await photon.reply(message_ref, text, thread=False)` reserves one reply per
  incoming message, shared with automatic answers and `photon.reply_file`.
  Identical retries return the stored receipt, different content is refused,
  definite authentication or input errors release the reservation, and uncertain
  sends retain it to prevent duplicates.
- `await photon.send(text, key=None)` reserves an outbound send in
  `photon_sends` for unsolicited or scheduled texts. Non-empty `key` values make
  retries idempotent even offline.
- `await photon.send_file(file, name=None, key=None, audio=False)` and
  `await photon.reply_file(message_ref, file, name=None, thread=False, audio=False)`
  send an outbound file attachment up to 25 MiB from a local path or raw bytes.
  `name=` overrides a path's basename and is required for raw bytes, and
  `audio=True` marks a voice message. The Python binding streams 2 MiB chunks
  through `photon.stage_attachment` into a private `0700` staging directory
  under `$ALBEDO_HOME/photon-staging/`
  ([`staging.gleam`](src/albedo_ext_photon/staging.gleam)) so large files never
  exceed the 8 MiB kernel RPC frame cap or the 16 MiB helper stdio line cap. The
  daemon hashes the staged file and stores only a compact JSON fingerprint
  (`filename`, `sha256`, `size`, `audio`) with `kind = 'attachment'` in
  `photon_sends` or `photon_replies` rather than raw blobs in SQLite, then
  removes the staged file on every exit path and prunes stale files older than
  15 minutes. The helper uploads bytes with `AttachmentService/UploadAttachment`
  (120 s timeout) and sends with `MessageService/SendAttachmentMessage` (30 s
  timeout, referencing the returned `attachment_guid`), inside a 160 s daemon
  call timeout and a dedicated send worker so slow uploads do not block replay
  acknowledgements or chat actions. Failures during `UploadAttachment` occur
  before any message is sent and release the reservation for safe retries.
  `SendAttachmentMessage` follows the same definite-refusal and
  uncertain-delivery rules as text sends.
- `await photon.react(message_ref, emoji)` sends a Tapback (single grapheme, at
  most 64 bytes), rate-limited in `photon_reactions` to one attempt per message
  and one per minute per chat.

Failures raise `PhotonError`. Incoming messages are external conversation.

## Session moves

[`transfer.gleam`](src/albedo_ext_photon/transfer.gleam) leaves pairing,
checkpoints, send and reply receipts, and reaction reservations on the source
daemon, stops its helper, and refuses new source inputs and reservations. Pair
the target daemon explicitly to start a new checkpoint.

## Release inventory

The read-only release observer counts durable outbox rows, pending reads and
unconfirmed reply and send reservations, plus the manager's helper and automatic
sender presence and retry state. This is partial evidence; inbound helper
buffers, remote effects and other workers remain unobserved.
