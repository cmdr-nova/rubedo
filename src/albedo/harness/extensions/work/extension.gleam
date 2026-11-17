import albedo/harness/extensions/work/ledger as work
import albedo/harness/extensions/work/migrations/cwd
import albedo/harness/extensions/work/rpc
import albedo/harness/sdk/client_api
import albedo/harness/sdk/command.{Argument}
import albedo/harness/sdk/extension as harness_extension
import albedo/harness/sdk/follow
import albedo/harness/sdk/host
import albedo/harness/sdk/migration
import albedo/harness/sdk/service as http_service
import albedo/harness/sdk/storage
import gleam/http

import albedo/harness/extensions/work/service
import albedo/harness/extensions/work/transfer
import albedo/harness/sdk/capability

pub fn extension() -> harness_extension.Extension {
  harness_extension.Extension(
    "work",
    "A durable revision-checked work ledger shared by humans and agents.",
    [],
    [
      harness_extension.TransferPlugin(transfer.adapter()),
      harness_extension.CommandPlugin([
        command.resource(
          "/work",
          "Show the shared work ledger, or change it: add <title>, edit <id> <title>, status <id> <status>, remove <id>. The agent is told about every change.",
          [
            Argument(
              "action",
              "what to change; omit to list the ledger",
              False,
              ["add", "edit", "status", "remove"],
            ),
            Argument(
              "details",
              "add: <title> · edit: <id> <title> · status: <id> <open|active|blocked|done|cancelled> · remove: <id>",
              False,
              [],
            ),
          ],
        ),
      ]),
      harness_extension.ClientPlugin([
        client_api.Command(
          "/work",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation_defaults(
              "listWork",
              http.Get,
              "/extensions/work/items",
              200,
            ),
            query: [#("workspace", client_api.Session("/workspace"))],
          ),
        ),
      ]),
      harness_extension.GlancePlugin(service.sidebar, service.resource_url),
      harness_extension.ServicePlugin(http_service.json(
        65_536,
        service.dispatch,
      )),
      // A defaulted column and an index: a build without them reads the
      // rows it knows.
      harness_extension.MigrationPlugin(harness_extension.SchemaMigration(
        "work_cwd",
        migration.Additive,
        cwd.apply,
      )),
      harness_extension.CleanPlugin(fn(db, session) {
        storage.forget_session(db, ["work"], session)
      }),
      harness_extension.FollowPlugin(fn(db, change) {
        case change {
          follow.WorktreeRemoved(workspace, path, origin) ->
            work.reattribute_workspace(db, workspace, path, origin)
          follow.Forked(..) | follow.Truncated(..) -> Ok(Nil)
        }
      }),
      harness_extension.ToolPlugin(
        "Humans and agents share this revision-checked work ledger; every call is async. await work.list(after=0, limit=50), work.get(id), work.create(title, notes=\"\", parent=None), work.update(id, revision=, title=, notes=, status=), and work.delete(id, revision=) return item records: item.id and item[\"id\"] both work, and so do revision, status, title, notes, and parent. Status is open, active, blocked, done, or cancelled. Pass the revision you last read; a stale one raises WorkError, so get the item again. Keep execution status separate from work status. People manage the same ledger with /work, and their changes reach you as notes.",
        [],
        ["work"],
        [
          #("work", fn(context: host.Context, method, args) {
            rpc.handle(
              context.storage,
              context.origins,
              context.workspace,
              method,
              args,
            )
          }),
        ],
      ),
    ],
    harness_extension.storage_initialise(work.initialise),
    tables: work.tables,
    uses:,
  )
}

/// The host capabilities this extension uses: it posts work notices to sessions
/// and announces work changes.
pub const uses = [capability.Inbox, capability.Invalidate]
