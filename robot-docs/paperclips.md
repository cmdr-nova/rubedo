# Paperclips

[The paperclips extension](../packages/albedo_ext_paperclips/src/albedo/harness/extensions/paperclips/extension.gleam)
records friction for user review through `/paperclips`. Urgent information still
belongs in the normal reply.

## Python

[The Python plugin](../priv/python/albedo_plugins/paperclips.py) exposes
`await vent(topic, message, suggestion="", title="")`, `await vents(limit=20)`,
and `await resolve_vent(id, note)`. Topics are `harness`, `workflow`, `bug`,
`user`, and `other`. The extension instructs the model to check for duplicates
before filing and to resolve only a vent its change fixed.

## Review

[The service](../packages/albedo_ext_paperclips/src/albedo/harness/extensions/paperclips/service.gleam)
exposes a list and individual resources. Its page offers acknowledge, reply,
resolve, dismiss, and delete actions. Updates and deletes require a matching
resource ETag. A reply is saved before notification is attempted. The response
reports whether notification was queued or failed. A failed notification does
not erase the saved reply.

## Storage

[The ledger](../packages/albedo_ext_paperclips/src/albedo/harness/extensions/paperclips/ledger.gleam)
stores vents across sessions, including their workspace, status, reply, and
resolution. It validates creation text and reply and resolution sizes on updates
before writing. The extension contributes schema migrations for older tables.
See [storage migrations](migrations.md).
[RPC handling](../packages/albedo_ext_paperclips/src/albedo/harness/extensions/paperclips/rpc.gleam)
connects the Python calls to the ledger.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Agents](agent-sessions.md)
- [Storage migrations](migrations.md)
