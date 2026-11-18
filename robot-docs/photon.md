# Photon iMessage

[Pair a contact](../docs/photon.md) to receive direct iMessage texts in an
existing session. The
[extension](../extensions/photon/src/albedo_ext_photon.gleam) registers its
inbox storage and the session-scoped Python reply binding. The
[manager](../extensions/photon/src/albedo_ext_photon/manager.gleam) owns the
helper process and checks selection and the direct network route.

## Receive a text

The [Photon helper](../tools/photon/albedo-photon) connects over TLS and
resolves the configured recipient to a direct chat. Its
[replay reader](../tools/photon/bridge.mjs) polls Photon's ordered event log.
The first replay establishes the starting sequence. Subsequent replays admit
incoming text from the paired sender and chat.

The [ledger](../extensions/photon/src/albedo_ext_photon/ledger.gleam) posts an
external event to the [inbox](inbox.md) and advances the pairing's checkpoint in
the same transaction. The manager acknowledges a sequence after commit. An
incoming text waits for a running turn to finish. The inbox key includes the
message GUID, so replay can repeat a delivery without starting a second turn.

## Reply in Messages

The agent calls `await photon.reply(message_ref, text)` with the GUID shown on
the incoming event. The daemon checks the calling session and the saved message
reference. The helper sends the reply to the paired chat and returns the sent
message GUID. The agent can then call `await end_turn()`. The ledger reserves
one reply per incoming message before sending. Repeating the same reply returns
its stored receipt. A definite authentication or input refusal releases the
reservation for a corrected reply. If the daemon loses the outcome of a send, it
reports uncertain delivery and leaves the reservation in place to prevent a
second text.

A session move leaves its pairing, checkpoint, and reply receipts on the source.
After the move, the source stops the helper and refuses new inputs and reply
reservations. Pair the target daemon explicitly to start a new checkpoint. See
the
[transfer adapter](../extensions/photon/src/albedo_ext_photon/transfer.gleam).

See also [Discord](discord.md) for the shared helper-process pattern and
[outbound routes](network.md) for network configuration.
