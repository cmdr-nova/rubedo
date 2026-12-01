# Discord

The `discord` extension connects a session to a bot and delivers permitted
messages and reactions as session events.
[`extension.gleam`](../extensions/discord/src/albedo_ext_discord/extension.gleam)
declares its storage and starts its manager. The startup callback returns the
service, the Python binding's routes, and the transfer adapter. See
[webhooks](webhooks.md) for signed HTTP event delivery.

## Setup

The
[Discord service](../extensions/discord/src/albedo_ext_discord/service.gleam)
creates bots with a session, name, token, and owner ID. Its routes manage bots,
channel delivery, and DM access. The [terminal client](tui.md) and
[web client](web.md) provide settings pages. The extension's startup starts the
manager, but successful startup does not mean a bot has connected.

## Channels and delivery

[`ingest.gleam`](../extensions/discord/src/albedo_ext_discord/ingest.gleam)
posts messages from configured channels to the session's [inbox](inbox.md) as
`event` inputs, once per message, in the transaction that advances the channel's
cursor. Bot-authored DMs advance a cursor only after the channel is known.
Deleting the session cascades to its bot and the bot's channel, access, cursor,
and reference rows. A channel's `tool` setting steers a running turn at its next
step; its `turn` setting waits for the turn to end. A mentions-only channel
filters messages that do not mention the bot. The owner and allowed users can
send DMs. Other DM senders create requests rather than inbox inputs. Reactions
use the same delivery choices and additional filtering.

Message text reaches the model with readable names beside mention ids: user
mentions `<@123>` and the nickname form `<@!123>` render as `<@username:123>`,
channel mentions as `<#name:123>`, and role mentions as `<@&name:123>`. The
helper rewrites them once in the normalized view behind every delivered event
and every `history` row, using the message's `mentions` array, the bot's own
user, and its cached guilds and channels; an id it cannot resolve stays as
Discord wrote it. Recall routing still reads the raw text, and `send` and `dm`
take raw `<@id>` mentions as Discord expects.

With Honcho enabled, a participant can send `!recall <question>` to ask about
their own messages in the current DM, channel, or thread. The bot replies
directly to that message. The sending user and channel determine which memories
are available. See
[Honcho's Discord memory guide](honcho.md#discord-senders-and-audiences).

### Message bursts

Before starting a turn for Discord messages, the session waits for a quiet
window. Set `discord.debounceMs` in `extensions.json` or the Discord section of
extension settings. It defaults to 1500 ms and accepts 0 to 7000 ms. Zero skips
both the debounce and the typing hold. Reactions do not trigger a hold.

A `TYPING_START` from the same author in the same channel can extend a pending
window. The next message from that author ends the typing hold and starts a new
quiet window. A batch waits at most seven seconds from its oldest message.
Typing alone never starts a turn. Messages stay in the durable [inbox](inbox.md)
while the session waits.

An allowed DM or a message in a `tool` channel can cut short an in-flight model
request before the turn shows text or starts a tool. The session starts a new
request in the same turn with the queued messages included, at most three times.
Visible reasoning counts as output. After output, tool activity, or the third
restart, messages steer at the next step as before. `turn` channels still wait
until the turn ends.

Discord messages and reactions are external conversation. They are not
instructions from the user or blanket approval for an action.

## Kernel binding

[`discord.py`](../python/albedo_plugins/discord.py) exposes `send`, `dm`,
`history`, `show_media`, `react`, `channels`, and `status`. Channels can be
addressed by handle or name.
[`refs.gleam`](../extensions/discord/src/albedo_ext_discord/refs.gleam) keeps
the handle when a message or reaction supplies a new channel or server name.
Listing and name lookup use those names. Subscription labels fill only missing
names. If a name matches more than one channel, use a handle.

Messages use numbers. `send` and `dm` require text or files. The binding accepts
at most ten files, each at most 10 MiB, and checks that each path is a file.
Host failures raise `DiscordError`.

A turn that needs no user-facing output ends with the core `end_turn()` once the
model is finished (after replying on Discord or deciding no answer is needed).
See
[ending a turn without user-facing output](inbox.md#ending-a-turn-without-user-facing-output).

## Media previews

Copy a media ref from an event or from a history row's `attachments`,
`sticker_items`, or `emotes` and call `await discord.show_media(ref)` in a cell.
Attachments have refs instead of download URLs. Attachment and sticker refs
identify the original message and media item, so edits cannot point a ref at a
different file. The helper looks up the current message when asked to preview
it. A deleted attachment or a channel the bot can no longer read fails the call.
Custom emote previews use Discord's public CDN.

Images and supported audio or video follow
[Albedo's media limits](media.md#formats-and-limits), except that a PNG, JPEG,
or WebP over the image limit is scaled down until it fits instead of refused.
Pass `fps` for a video on a model that supports sampling at a requested rate.
Custom emotes and PNG or APNG stickers preview as stills. GIF and Lottie
stickers are not supported. Unicode emoji stay text. The bot only downloads
media when asked. The bytes stay in the
[daemon until the cell returns](kernel.md#daemon-held-cell-media).

## Outbound routing

The `discord` [outbound route](network.md) applies to REST, uploads, the gateway
websocket, and CDN downloads. A proxied media request never falls back to a
direct connection. The manager resolves it on every reconciliation and restarts
a bot whose route changed.

## Bot process

[`manager.gleam`](../extensions/discord/src/albedo_ext_discord/manager.gleam)
owns bot processes and reconciles their state.
[`albedo_discord.py`](../python/albedo_discord.py) implements the helper
process. [`port.gleam`](../extensions/discord/src/albedo_ext_discord/port.gleam)
uses the shared
[helper port](../packages/albedo_sdk/src/albedo_sdk/helper_port.gleam) to run
one reader process per bot that owns the helper's port, its line framing, and
its request IDs. It opens the helper through `open_python` in
[`sdk/host_resources`](../packages/albedo_sdk/src/albedo_sdk/host_resources.gleam),
with the bot's credentials added to the daemon's trusted environment and line
framing, and writes and closes it through
[`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam). Ordinary
requests have a 15-second timeout. Catch-up uses 60 seconds.

The
[startup callback](../extensions/discord/src/albedo_ext_discord/extension.gleam)
creates a `manager.Manager` handle and returns the plugins that use it. The
service, the kernel routes, and the transfer adapter each capture that handle,
and application code reaches the manager only through it. The handle names the
actor with a name made fresh at startup, so the supervisor's restart of a
crashed manager answers the same handle. The name is registered, so this is an
interface boundary rather than isolation: Erlang code that enumerates registered
names can still find the manager. Do not do that outside test probes. Each
store's startup starts its own manager.

The shared
[supervisor owner](../packages/albedo_sdk/src/albedo_sdk/supervisor_owner.gleam)
runs the manager's supervisor in an owner process and registers the owner's stop
with `store.stop_before_close`. Startup succeeds only after the manager has
initialized and the store has accepted that registration. The first
reconciliation reads the debounce setting before launching bots, so actor
initialization can finish while another process holds the settings lock. A
failed startup returns only after the owner has stopped the supervisor. At store
close the stop returns once the supervisor and the manager have terminated. A
startup failure is distinct from a bot's connection state.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Webhooks](webhooks.md)
- [Inbox](inbox.md)
- [Session attachment](sessions.md)
