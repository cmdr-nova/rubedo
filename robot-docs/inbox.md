# Inbox

A session's inbox is the durable queue of everything the session will read. A
person's messages with their attachments, editor prompts, continuations, letters
between agents, webhook deliveries, Discord events, scheduled prompts, extension
notes, and job and cell completion notices all wait there in order.
[`mail.gleam`](../src/albedo/daemon/mail.gleam) owns the storage, the `mail`
table. [`inbox.gleam`](../src/albedo/daemon/inbox.gleam) turns its rows into
submissions and queue items.

Two inputs stay outside it. A shell command receipt keeps its own durable state
in [`shell_commands.gleam`](../src/albedo/daemon/shell_commands.gleam) and
attaches to the transcript without a turn while the session is idle. The notice
a resumed turn starts with after a restart is written by the session itself.

## Rows

A row waits while its `delivered_at` and `dropped_at` are null. Its `position`
orders the waiting rows of one recipient; a new row goes last.

- A letter from an agent, a webhook, or Discord stores only its body.
- An input that carries more stores its whole submission in `payload`,
  attachments included, and the line people see in `display`
  (`mail.insert_carrying`). The payload is released when the row is delivered or
  dropped.
- A person's input (`chat`, `continue`, or `acp`) shares its id with its
  operation receipt. See [operations](operations.md).

[`sdk/letter`](../src/albedo/harness/sdk/letter.gleam) names the kinds. How a
row reaches a running session follows its source, in
[`turn.source_rule`](../src/albedo/daemon/turn.gleam):

| Delivery    | Meaning                                       | Rows                                            |
| ----------- | --------------------------------------------- | ----------------------------------------------- |
| `steer`     | joins a running turn at its next step         | `chat`, `continue`, agent letters, `event_tool` |
| `wait`      | waits for the running turn to end             | `webhook`, `event_turn`, job and cell notices   |
| `alone`     | takes a turn of its own                       | `acp`                                           |
| `next_turn` | rides with the next turn and never starts one | `event_next`, the extension notes               |

A resting session starts a turn for every delivery but `next_turn`. A scheduled
prompt is a `chat` row from `schedule`, so it steers like a typed message. A
heartbeat skips a busy session.

## Admission

1. A producer stores the row, in the transaction that writes its own records
   when it has them: an operation receipt, a child's creation, a webhook
   delivery, a schedule's advance.
2. It offers the row to the session (`mail.deliver` for a letter,
   `session.submit_stored` for a carried submission). The session admits it like
   any submission. A row it already holds or committed is accepted again without
   a second copy.
3. A session reads all its waiting rows, in order, when it loads
   (`mail.queued`).
4. The registry's dispatcher runs on its tick and when a hand-off failed
   (`mail.waiting`). It visits each session holding a waiting row that starts a
   turn (`mail.recipients`), loads it if it is not running, and offers the rows
   it does not hold (`session.held`, `mail.queued_except`). A row that only
   rides along never makes the dispatcher load a session.
5. The commit that writes a row into the transcript marks it delivered
   (`mail.receive`).

Store before offering. Do not submit to a session directly: an input that skips
the inbox is lost on restart and invisible to the queue. Extensions use
[`sdk/mail`](../src/albedo/harness/sdk/mail.gleam) for letters, `command.Note`
for notes, and [`sdk/wake`](../src/albedo/harness/sdk/wake.gleam) for completion
notices.

## Completion notices

A finished job or background cell whose result nobody read is stored as a notice
through `wake.deliver`, which answers its inbox id. The kernel's
[`albedo_notices`](../priv/python/albedo_notices.py) watches each notice it
stored. Once everything a notice names was read, awaited, or stopped, it is
withdrawn (`wake.withdraw`, a `command.QueueDrop`). The kernel asks every 2
seconds which of its notices still wait, and stops watching the ones the session
took. A cell awaits `albedo_notices.settle` before it reports its result, so a
notice the cell made old news is withdrawn before the turn can end.

## Managing the queue

The mail extension serves the queue in
[`mail/queue.gleam`](../src/albedo/harness/extensions/mail/queue.gleam), and
`/queue` opens it. The terminal client shows it as a page with drop (`ctrl+x`),
move to the front (`ctrl+t`), and clear actions. The web client's queue panel
uses the same routes. [The OpenAPI document](../docs/openapi.yaml) has them
under `/extensions/mail/sessions/{session_id}/queue`.

- The session owns its queue. The routes read and edit it through the command
  bridge (`command.QueueRead`, `QueueDrop`, `QueueArrange`).
- Dropping a person's input cancels its receipt, as cancelling the input does.
- A dropped row stays as a record. A producer that deduplicates by id, such as
  Discord catch-up or a repeated webhook delivery, does not store it again.
- A row the running turn already took cannot be dropped or moved.
- When what the session holds changes, it publishes an `extension` invalidation
  for the queue page's URL (`queue.url`).

A stop cancels a person's waiting inputs. Letters, events, and notices stay in
the inbox and the dispatcher offers them again, so they can start the next turn.
Rows that only ride along stay queued. Clear the queue to drop them all.

## Limits

The inbox holds at most 1000 waiting rows per session (`mail.pending_limit`),
counting every kind. A person's input that finds it full is rejected with
`429 queue_full`. A letter producer gets the error and keeps its own record. A
due schedule is not advanced and tries again on the next tick. The queue page
reads and lists only the first 200 rows (`command.QueueRead` takes the limit)
and counts the rest.

A loaded session holds every waiting row decoded in memory, attachments
included, so the session actor's memory grows with its queue up to that limit.

## Storage upgrades

[`mail_kinds`](../src/albedo/daemon/migrations/mail_kinds.gleam) copies an older
table into the current kind check. It keeps the `mail_remote` rows that cascade
from the old table.
[`pending_inputs_inbox`](../src/albedo/daemon/migrations/pending_inputs_inbox.gleam)
moves inputs from the retired `pending_inputs` table into the inbox at startup,
and again when a transfer from an older daemon activates. See
[storage migrations](migrations.md).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Durable operation admission](operations.md)
- [Session attachment](sessions.md)
- [Agents](agent-sessions.md)
- [Webhooks](webhooks.md)
- [Discord](discord.md)
