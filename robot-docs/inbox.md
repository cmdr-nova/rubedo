# Inbox

A session's inbox is its queue. Everything the session will read waits there in
order, and nowhere else:

- a person's messages with their attachments, editor prompts, and continuations
- letters between agents, webhook deliveries, Discord events, and
  [MCP Events](../extensions/mcp/README.md#upstream-events)
- scheduled prompts, notes from extensions and the daemon, and the kernel's
  notices about its namespace
- job and cell completion notices, shell command receipts, and the notice a turn
  resumed after a restart reads first

[`mail.gleam`](../apps/albedo/src/albedo/storage/mail.gleam) owns the storage,
the `mail` table. [`inbox.gleam`](../apps/albedo/src/albedo/session/inbox.gleam)
turns rows into submissions and queue items. The session keeps no queue of its
own. It holds only the rows its running turn took, until the commit that writes
them marks them delivered.

Some inputs are written by the turn itself rather than read from the inbox: the
model's own output, tool results, and hook context after a call. So are notes
written in the same commit as a change the session applies to itself: a model
switch, changed capabilities or context with the pinned prompt, a rewind's
summary, image fitting, and the salvage of a cut-off reply.

## Posting an input

[`sdk/input`](../packages/albedo_sdk/src/albedo_sdk/input.gleam) is the one way
an extension or a daemon module gives a session something to read. An `Input`
says who it is for and from, what it is, its text and the line people see for
it, when it is read, and an optional key. An extension posts it through the
`input.Inbox` its context carries, as in
`daemon.inbox.post(daemon.storage, input)`. The record's `post` stores it. Its
`post_in` stores it in the caller's transaction, so it commits with the
producer's own records or not at all: a webhook delivery, a Discord message's
channel cursor, an MCP Events cursor, a schedule's advance. `input.note` builds
a note.

An extension can file related `event` rows under its own grouping and call
`defer_events_in` in the posting transaction. The row's deadline can delay an
idle turn started only by held events. A typing hint can extend a pending window
without posting a row. These deadlines do not stop a running turn from reading
what steers it, unlike a person's edit hold. See
[Discord message bursts](../extensions/discord/README.md#message-bursts).

| From                   | Who                                                            |
| ---------------------- | -------------------------------------------------------------- |
| `Person`               | the person the session works for                               |
| `Agent(session, name)` | another agent session                                          |
| `Outside(name)`        | someone outside the daemon: a webhook's sender, a Discord user |
| `Daemon(origin)`       | the daemon or an extension (`origin` labels it)                |

| Key           | Meaning                                                                           |
| ------------- | --------------------------------------------------------------------------------- |
| `Unkeyed`     | every post stores a row                                                           |
| `Once(k)`     | the row's id is `k`, and posting `k` again stores nothing, even after it was read |
| `Filed(k, g)` | as `Once(k)`, and the row is filed under `g`, the producer's grouping             |
| `Latest(k)`   | a newer post under `k` replaces the row still waiting under it                    |

The record's `withdraw` takes the row posted under a key out of the queue while
it still waits. Withdrawing one already read changes nothing. Its `waiting` says
which keys still wait. Both reach one session's letters, so they keep the
session rule of the history reads: a handle withdraws from or reads the queue of
the session it is bound to, and another session's only when its extension
declares `Correspondence`. A post reaches any session under `Inbox`. A post
refused for a full inbox answers `Full`, which a producer reports in its own
terms. Producers never name rows, positions, or sessions' actors.

The SDK does not import the inbox's daemon module. An `input.Inbox` and a
`mail.Letters` are records of the daemon's own functions, which
[`inbox.extension_inbox`](../apps/albedo/src/albedo/session/inbox.gleam) and
[`mail.letters`](../apps/albedo/src/albedo/storage/mail.gleam) build. The host
passes them to extensions as a capability in each context that may post or read
letters:

- `extension.Setup.inbox` reaches initialisers. The webhooks, Discord, and mail
  extensions create the inbox tables first because their own tables refer to
  them. Webhooks also moves deliveries stored before the inbox into it.
- `extension.Startup.inbox` reaches startup callbacks, such as the Discord
  manager that posts gateway messages.
- `extension.Daemon.inbox` reaches services.
- `extension.Preparation` carries `letters`, not an inbox, for owned managed
  contributions.
- `host.Context` carries `inbox` and `letters` for kernel host routes.

Each operation runs the daemon's code on the caller's connection, so commit and
after-commit order are the same as a direct call. Daemon modules call
`mail.post_input`, `mail.post_input_in`, and `mail.withdraw` directly. Do not
keep an inbox in process-wide state, and do not build another one in an
extension.

A producer that shows where its posts stand reads them through
[`sdk/mail`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam), not through SQL
on `mail`: `statuses_in` reads letters by ID, which is a `Once` key, `queued_in`
reads the letters still waiting for some sessions, and `undelivered_in` and
`delivered_in` page the letters filed under one grouping by whether they were
delivered. A filed letter keeps its grouping as its key, the column a `Latest`
key uses, so filing adds no column a transfer would carry, and partial indexes
on the key hold the delivered and the undelivered ones apart. Choose a grouping
no `Latest` key of the recipient can equal, such as a prefixed id. `file_in`
files letters a producer posted before it filed them, and leaves a letter that
has a key alone. All run on the caller's connection and need the `Inbox`
capability. Their statements run in core's
[`mail`](../apps/albedo/src/albedo/storage/mail.gleam), next to the inbox's
schema ([core table operations](extensions.md#core-table-operations)):
`sdk/mail` checks the capabilities and the session rule, and `file_in` checks
the recipients of the letters it found before it files them, in the caller's
transaction. They keep the session rule of the history reads: a handle reaches
the letters to the session it is bound to, and another session's only when its
extension declares `Correspondence`
([extension capabilities](extensions.md#extension-capabilities)). Webhooks reads
its deliveries' letters this way
([extension storage](extensions.md#extension-storage)).

Letters between agents go through `host.Context.send_mail`, which
[`kernels.gleam`](../apps/albedo/src/albedo/runtime/kernels.gleam) binds to the
calling session and
[`forwarding.send`](../apps/albedo/src/albedo/transfer/forwarding.gleam). It
resolves the address, forwards to another daemon when needed, and posts the
letter. The [`mail.Letters`](../packages/albedo_sdk/src/albedo_sdk/mail.gleam)
in a context reads which requests a session owes and has open, under the same
session rule. The session itself stores two inputs: a person's input, in the
transaction that records its operation receipt (`inbox.insert`, see
[operations](operations.md)), and the restart notice, at the front of the queue
(`inbox.post_first`).

## Rows

A row waits while its `delivered_at` and `dropped_at` are null. Its `position`
orders the waiting rows of one recipient. A new row goes last, and the restart
notice goes first. `deliver` says when the session reads it, and `key` names a
`Latest` row. A person's input carries its whole submission in `payload`,
attachments included, and the line people see in `display`, and the payload is
released when the row is delivered or dropped. Its id is its operation
receipt's.

[`sdk/letter`](../packages/albedo_sdk/src/albedo_sdk/letter.gleam) names the
kinds and the deliveries. The kind says what a row is, and the delivery says
when it is read:

| Delivery    | Meaning                                                       | Default for                                       |
| ----------- | ------------------------------------------------------------- | ------------------------------------------------- |
| `steer`     | joins a running turn at its next step                         | `chat`, `continue`, agent letters, `event`, `job` |
| `wait`      | waits for the running turn to end                             | `webhook`                                         |
| `alone`     | takes a turn of its own                                       | `acp`                                             |
| `next_turn` | joins a running turn at its next step, and never starts one   | `note`                                            |
| `attach`    | joins a running turn at its next step, and writes now at rest | `shell`                                           |

A producer may choose another delivery: a Discord channel set to wait for the
turn posts `event` rows that `wait`. A resting session starts a turn for
`steer`, `wait`, and `alone` rows. A scheduled prompt is a `chat` row from
`schedule`, so it steers like a typed message and its final text stays in the
session transcript instead of delivering automatically to external channels. The
posted prompt text tells the model to call a channel's send API explicitly when
it needs to notify externally, while the transcript display keeps the short
`[scheduled <kind> #<id>]` prefix. A heartbeat skips a busy session.

The registry's dispatcher delivers scheduled prompts on its tick. It asks the
`due` callback of every declared extension's `SchedulePlugin`, quarantined ones
included, for occurrences due now. Core reads them with `runtime.schedules`. The
[schedule extension](../extensions/schedule/src/albedo_ext_schedule/extension.gleam)
answers from its own table. For each occurrence the dispatcher checks the
session's move state and calls the occurrence's `advance` in the same
transaction that posts the prompt. A failed `due` read is logged and the next
tick reads again. See
[`dispatch_schedules`](../apps/albedo/src/albedo/session/registry.gleam) and the
[plugin contract](plugins.md#daemon-contributions).

## Reading the queue

The session reads its inbox whenever it decides something: when a row arrives,
when a turn ends, at each step of a running turn, and when it loads. It first
reads an index of the waiting rows it has not taken: id, kind, delivery, and
stored bytes (`mail.index`). The rules in `turn.gleam` pick from that index, and
only the picked rows are read whole (`inbox.take`).

- `turn.opening`: the rows a new turn starts with. An `alone` row goes by
  itself, and the rows ahead of one go without it. Rows that only ride along go
  ahead of the rows that start the turn, so what started it is the last input
  the model reads, and each group keeps its queue order.
- `turn.steering`: the rows that join the running turn at its next step. None
  join a turn read alone.
- `turn.attached`: the rows a resting session writes into its transcript at
  once, without a turn: shell receipts, and the notes a moved session is left
  about what still reached it.
- `turn.left_behind`: what a session that moved away writes into its transcript
  for whoever reads it there: every row that never starts a turn. The dispatcher
  settles the rows that would: a letter is refused or forwarded, and anything
  else is dropped with the reason.

Each batch takes at most 64 rows and 32 MiB of stored bytes, and the first row
is always taken. A new turn whose bounds stop short of any row that starts a
turn takes the first such row too. The rest wait in the inbox for the next step
or turn, so a session's memory does not grow with its queue.

Sending an agent letter (`mail.post` / `mail.insert`, including `mail.submit`
and `mail.request`) to a closed child or peer is rejected, naming the closed
session. When [`family.close`](../apps/albedo/src/albedo/session/family.gleam)
closes a session, queued `task`, `request`, and `message` letters waiting in its
inbox are dropped and a bounce notice letter (`message`) is sent back to each
local open sender (`mail.bounce_closed_in`). A closed agent leaves any remaining
unread rows (such as letters already sent from outside, answers, and the notices
of its finished jobs and cells) in its inbox, and reads none of them: a job that
finishes after the close does not wake it to keep working. It still reads a
person's input and the daemon's notes.

## Telling the session

1. A producer posts the row, in its own transaction when it has records to
   commit with it.
2. Once that transaction commits, the session is told
   ([`store.after_commit`](../packages/albedo_sdk/src/albedo_sdk/store.gleam),
   `mail.put`). A running session registered `mail.register` when it started. It
   rereads its inbox, publishes the queue change, and starts a turn when it
   rests and a waiting row starts one. A running turn reads the row at its next
   step or when it ends. An event filed for a burst can restart a request that
   has not shown output or started a tool. It joins that request through the
   normal steering batch.
3. A session that is not running wakes the registry's dispatcher
   (`mail.waiting`). The dispatcher also runs on its tick. It loads each session
   holding a waiting row that starts a turn (`mail.recipients`), and settles the
   rows of a session that moved to another daemon. A row that does not start a
   turn never makes it load a session.
4. A session reads its inbox when it loads, and starts a turn when a waiting row
   starts one.
5. The commit that writes a row into the transcript marks it delivered
   (`mail.receive`).

Children that fail together land in one turn: a resting parent holds for 400 ms
after a child's failure letter arrives, so its siblings' join it. A child or
peer that cannot start a turn at all, such as one whose provider account needs
sign-in, sends the same kind of letter to each agent with a task, request or
message waiting in its inbox, once per distinct reason while it keeps retrying
every 15 s (`failed_queued`).

Store before telling, and tell only after the commit. Do not hand a session a
submission directly: an input that skips the inbox is lost on restart and
invisible to the queue.

## Notices

A finished job or background cell whose result nobody read is posted as a `job`
row that joins the running turn at its next step, while the model can still act
on the result, and starts a turn when the session rests. Held until the turn
ended, it reached a model that had already reported. The kernel's
[`albedo_notices`](../python/albedo_notices.py) chooses each notice's key and
sends `{key, display, text}` to `jobs.completed` or `cells.completed`
([`sdk/notice`](../packages/albedo_sdk/src/albedo_sdk/notice.gleam)), posted
`Once` under that key. It watches the notice until everything it names was read,
awaited, or stopped here, then withdraws it by key (`jobs.withdraw`,
`cells.withdraw`). A cell awaits `albedo_notices.settle` before it reports its
result, so a notice the cell made old news is withdrawn before the step can end.
The kernel never learns row ids and never polls.

A kernel started before notice keys outlives a daemon upgrade and keeps the
older protocol until it is replaced: it sends no key, keeps the key the route
answers, withdraws by `ids`, and asks `jobs.waiting` or `cells.waiting` which
still wait. The routes accept all of it, so a job or cell that finishes across
an upgrade still reports. A kernel that is upgraded to the new bundle loses the
old one's watchers, so a notice it posted may still start a turn after its
result was read.

The kernel's own notice (variables restored or lost, a restart) is a note from
`kernel` posted under `Latest("kernel-notice")`
(`session_namespace.set_notice`), so a newer notice replaces one no turn has
read yet.

A finished shell command's receipt is the person's own input, posted `Once`
under the command's id (`shell_commands.receipt`), and again for any receipt a
session finds unattached when it loads.
[`shell_commands.gleam`](../apps/albedo/src/albedo/commands/shell_commands.gleam)
keeps the command's output and its attachment and delivery state.

## Ending a turn without user-facing output

A letter, a notice, or an event often needs no user-facing output once the model
finishes handling it. `end_turn(reason="", *, force=False)`, a core kernel name
in [`albedo_cells.py`](../python/albedo_cells.py) (`no_reply()` is an alias),
ends such a turn without user-facing output once its step's tool calls finish.
It refuses if the current cell has written to stdout or stderr or attached
media. The cell returns its output and media with the error. Call `end_turn()`
in a separate silent cell after reviewing that result, or pass `force=True` to
end the turn without seeing it. On success it calls `cells.end_turn`
([`kernel/cells`](../apps/albedo/src/albedo/kernel/cells.gleam)), which raises
the running turn's quiet slot (`turn.quiet`, through `command.QuietTurn`).
`cells.no_reply` stays accepted on the host route for kernels started before the
rename, and `end_turn` falls back to it if an older daemon refuses
`cells.end_turn` as unknown. When the step's tool calls finish, the turn ends
without another model request unless steering inputs or a `Stopping` hook hold
it open. When the turn continues onto another step, its quiet state resets for
that step, so subsequent steps stay active and must call `end_turn()` again if
they should also end without user-facing output. The optional `reason` stays in
the cell and is sent nowhere. Without a running turn the call fails with "no
turn is running".

- The quiet slot belongs to the step that raised it and resets whenever steering
  or a `Stopping` hook continues the turn, and each new turn starts without it.
- Outside a child's obligation to its parent, `end_turn()` (`quieted`) skips the
  agents extension's `"You owe a reply to"` block so a deliberate stop is
  honored, while an unanswered non-crossed `mail.request` still forwards the
  run's last words (`conversation.last_assistant_text`), sending
  `"(finished without writing anything)"` rather than an earlier turn's text. A
  child owing its parent still receives reminders unless a background job or
  backgrounded cell wake is pending.
- Job and cell notices end with `albedo_notices.IDLE`, which tells the model it
  can run as many cells as it needs and call `end_turn()` when finished.

## Managing the queue

The mail extension serves the queue in
[`mail/queue.gleam`](../extensions/mail/src/albedo_ext_mail/queue.gleam), and
`/queue` opens it. The terminal client shows it as a page with drop (`ctrl+x`),
move to the front (`ctrl+t`), and clear actions. The web client's queue panel
uses the same routes. [The OpenAPI document](../docs/openapi.yaml) has them
under `/extensions/mail/sessions/{session_id}/queue`.

- The session owns its queue. The routes read and edit it through the
  `command.Context` that `extension.Daemon.session_state` returns for the
  session (`command.QueueRead`, `QueueDrop`, `QueueArrange`), and the edits are
  made in the inbox itself. The service's handle is bound to no session, so
  those operations need `Correspondence`, which the mail extension declares
  ([extension capabilities](extensions.md#extension-capabilities)).
- Dropping a person's input cancels its receipt, as cancelling the input does.
- A dropped row stays as a record, so a `Once` key dropped from the queue, such
  as a Discord message on catch-up or a repeated webhook delivery, is not posted
  again.
- A row the running turn already took cannot be dropped or moved.
- When what waits changes, the session publishes an `extension` invalidation for
  the queue page's URL (`queue.url`).

A stop cancels a person's waiting inputs. Every other row stays in the inbox and
can start the next turn. Clear the queue to drop them all.

## Editing a waiting message

A person fixes a message they sent while the agent works by editing it where it
waits. The input resource has the routes (`…/inputs/{input_id}/hold` and
`…/edit`, in
[`http_sessions.gleam`](../apps/albedo/src/albedo/http/http_sessions.gleam)):

- A hold (`session.hold_input`) keeps a person's typed message from being read
  while they edit it. The session's queue stops at the first held row
  (`queued`), so neither it nor anything behind it joins the running turn or
  starts the next one, and the order the person sent things in holds.
- A hold lasts `session.hold_ms` and is renewed by asking again. One nobody
  renews lapses and the message is read as it was, so a client that went away
  cannot keep the queue stopped. Holds persist in `mail.held_until`, survive a
  restart, and restore a clamped timer for the remaining window.
- An edit (`session.edit_input`) puts a new message body in place of the waiting
  one: same id, same receipt, same position. It releases the hold. Pasted text
  and files of the edit are saved under a key of their own, so an edit that
  loses the race never rewrites a file the version already read points to.
- A message the running turn took, or one already delivered or cancelled,
  answers `409 input_not_waiting` to both. Only typed messages are held or
  edited.

Cancelling one waiting message without touching the turn is the queue's drop,
not `inputs/{input_id}/cancel`, which interrupts a turn that input started.

Both clients edit a person's own queued message the same way. Up in an empty
composer holds the latest one and loads it, with its attachments, into the
composer, and the draft that was there waits until the edit ends. Enter saves
the edit, Escape lets the message go as it was, and sending the composer empty
drops it. The terminal client keeps this in
[`chat_queue_edit.go`](../cli/internal/tui/chat_queue_edit.go). The web client
keeps it in [`transcript.svelte.ts`](../web/src/lib/transcript.svelte.ts), and
its queue panel shows a pencil on your waiting messages (clicking the text edits
too), and their × takes the message back into the composer instead of dropping
its text. Besides the messages it sent itself, it edits any item the queue marks
`editable`: a typed message whose text the queue holds whole, with no images,
files, pasted text or skills an edit from the queue would lose.

The web composer keeps the queue edit separate from the session's ordinary
draft. It shows when a hold or save is pending and keeps the submitted edit
visible until the save settles. Slash and shell syntax go into the edited
message as text. A failed save returns that text and its attachments to the same
session's draft. When the chat unmounts during an edit, it releases the hold and
puts the edit in the draft. A save already in flight still settles for its
original session. Reloading the page keeps the saved ordinary draft text. The
queue edit and its attachment bytes live in memory.

## Limits

The inbox holds at most 1000 waiting rows per session (`mail.pending_limit`),
counting every kind. A person's input that finds it full is rejected with
`429 queue_full`. A letter producer gets the error and keeps its own record. A
due schedule is not advanced and tries again on the next tick. The queue page
reads and lists only the first 200 rows (`command.QueueRead` takes the limit)
and counts the rest.

## Storage upgrades

[`mail_kinds`](../apps/albedo/src/albedo/storage/migrations/mail_kinds.gleam)
copies an older table into the current kind check. An older event kind said when
it was read. The copy splits it into `event` or `note` and its delivery. It
keeps the `mail_remote` rows that cascade from the old table.
[`pending_inputs_inbox`](../apps/albedo/src/albedo/storage/migrations/pending_inputs_inbox.gleam)
moves inputs from the retired `pending_inputs` table into the inbox at startup,
and again for imported sessions when a transfer activates. Mail imported from a
daemon that already assigned queue positions keeps those positions unless the
same session also carries legacy pending inputs. Legacy pending inputs keep
their saved queue order even when their timestamps tie or go backwards. At
startup, the mail schema assigns positions by arrival when it adds the position
column. Later startups retain existing queue positions. See
[storage migrations](migrations.md).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Durable operation admission](operations.md)
- [Session attachment](sessions.md)
- [Agents](agent-sessions.md)
- [Webhooks](../extensions/webhooks/README.md)
- [Photon iMessage](../extensions/photon/README.md)
- [Discord](../extensions/discord/README.md)
- [Plugins](plugins.md)
