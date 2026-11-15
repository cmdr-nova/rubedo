//// Extension storage findings that existed before extensions declared
//// their tables and received a scoped `sdk/storage` handle. Both lists
//// only shrink: a module that stops importing `sdk/store`, or stops
//// naming an undeclared table, must lose its entry, and a new finding
//// is never added here. Moving every extension onto its handle empties
//// both lists. Regenerate them with
//// `albedo-lint --storage-baseline --project . > tools/lint/src/albedo_lint/storage_baseline.gleam`.

/// Extension modules that import `albedo/harness/sdk/store`.
pub const raw_store_imports: List(String) = [
  "src/albedo/harness/extensions/agents/extension.gleam",
  "src/albedo/harness/extensions/agents/resources.gleam",
  "src/albedo/harness/extensions/agents/service.gleam",
  "src/albedo/harness/extensions/agents/sessions.gleam",
  "src/albedo/harness/extensions/artifacts/ledger.gleam",
  "src/albedo/harness/extensions/discord/extension.gleam",
  "src/albedo/harness/extensions/discord/ingest.gleam",
  "src/albedo/harness/extensions/discord/ledger.gleam",
  "src/albedo/harness/extensions/discord/manager.gleam",
  "src/albedo/harness/extensions/discord/refs.gleam",
  "src/albedo/harness/extensions/discord/rpc.gleam",
  "src/albedo/harness/extensions/discord/service.gleam",
  "src/albedo/harness/extensions/discord/transfer.gleam",
  "src/albedo/harness/extensions/imagegen/extension.gleam",
  "src/albedo/harness/extensions/lcm/core.gleam",
  "src/albedo/harness/extensions/lcm/extension.gleam",
  "src/albedo/harness/extensions/mail/extension.gleam",
  "src/albedo/harness/extensions/models/extension.gleam",
  "src/albedo/harness/extensions/paperclips/ledger.gleam",
  "src/albedo/harness/extensions/paperclips/migrations/reply.gleam",
  "src/albedo/harness/extensions/paperclips/migrations/resolution.gleam",
  "src/albedo/harness/extensions/paperclips/migrations/revision.gleam",
  "src/albedo/harness/extensions/paperclips/migrations/scope.gleam",
  "src/albedo/harness/extensions/paperclips/migrations/title.gleam",
  "src/albedo/harness/extensions/paperclips/notifications.gleam",
  "src/albedo/harness/extensions/paperclips/rpc.gleam",
  "src/albedo/harness/extensions/python/rpc.gleam",
  "src/albedo/harness/extensions/run/extension.gleam",
  "src/albedo/harness/extensions/schedule/extension.gleam",
  "src/albedo/harness/extensions/schedule/ledger.gleam",
  "src/albedo/harness/extensions/schedule/migrations/revision.gleam",
  "src/albedo/harness/extensions/schedule/service.gleam",
  "src/albedo/harness/extensions/schedule/transfer.gleam",
  "src/albedo/harness/extensions/web_search/extension.gleam",
  "src/albedo/harness/extensions/webhooks/ledger.gleam",
  "src/albedo/harness/extensions/webhooks/rpc.gleam",
  "src/albedo/harness/extensions/webhooks/transfer.gleam",
  "src/albedo/harness/extensions/worktrees/extension.gleam",
]

/// `#(module path, table)`: tables a module's SQL names that its
/// extension does not declare.
pub const undeclared_tables: List(#(String, String)) = [
  #("src/albedo/harness/extensions/agents/extension.gleam", "mail"),
  #("src/albedo/harness/extensions/agents/extension.gleam", "sessions"),
  #("src/albedo/harness/extensions/agents/resources.gleam", "session_family"),
  #("src/albedo/harness/extensions/agents/resources.gleam", "sessions"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "artifact_errors"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "artifact_files"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "artifact_state"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "artifact_versions"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "artifacts"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "session_family"),
  #("src/albedo/harness/extensions/artifacts/ledger.gleam", "sessions"),
  #("src/albedo/harness/extensions/discord/ingest.gleam", "discord_bots"),
  #("src/albedo/harness/extensions/discord/ingest.gleam", "discord_cursors"),
  #("src/albedo/harness/extensions/discord/ingest.gleam", "mail"),
  #(
    "src/albedo/harness/extensions/discord/ingest.gleam",
    "transfer_occurrences",
  ),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "discord_allowed"),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "discord_bots"),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "discord_channels"),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "discord_cursors"),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "discord_requests"),
  #("src/albedo/harness/extensions/discord/ledger.gleam", "sessions"),
  #("src/albedo/harness/extensions/discord/refs.gleam", "discord_channel_refs"),
  #("src/albedo/harness/extensions/discord/refs.gleam", "discord_message_refs"),
  #("src/albedo/harness/extensions/imagegen/extension.gleam", "transcript"),
  #("src/albedo/harness/extensions/lcm/extension.gleam", "session_extensions"),
  #("src/albedo/harness/extensions/lcm/graph.gleam", "transcript"),
  #("src/albedo/harness/extensions/paperclips/ledger.gleam", "paperclips"),
  #("src/albedo/harness/extensions/paperclips/ledger.gleam", "session_family"),
  #("src/albedo/harness/extensions/paperclips/ledger.gleam", "sessions"),
  #(
    "src/albedo/harness/extensions/paperclips/migrations/reply.gleam",
    "paperclips",
  ),
  #(
    "src/albedo/harness/extensions/paperclips/migrations/resolution.gleam",
    "paperclips",
  ),
  #(
    "src/albedo/harness/extensions/paperclips/migrations/revision.gleam",
    "paperclips",
  ),
  #(
    "src/albedo/harness/extensions/paperclips/migrations/title.gleam",
    "paperclips",
  ),
  #("src/albedo/harness/extensions/schedule/extension.gleam", "schedules"),
  #("src/albedo/harness/extensions/schedule/ledger.gleam", "schedules"),
  #("src/albedo/harness/extensions/schedule/ledger.gleam", "sessions"),
  #(
    "src/albedo/harness/extensions/schedule/migrations/revision.gleam",
    "schedules",
  ),
  #("src/albedo/harness/extensions/webhooks/ledger.gleam", "mail"),
  #("src/albedo/harness/extensions/webhooks/ledger.gleam", "sessions"),
  #(
    "src/albedo/harness/extensions/webhooks/ledger.gleam",
    "transfer_occurrences",
  ),
  #("src/albedo/harness/extensions/webhooks/ledger.gleam", "webhook_deliveries"),
  #("src/albedo/harness/extensions/webhooks/ledger.gleam", "webhook_hooks"),
  #(
    "src/albedo/harness/extensions/webhooks/ledger.gleam",
    "webhook_permissions",
  ),
  #("src/albedo/harness/extensions/worktrees/extension.gleam", "session_family"),
  #("src/albedo/harness/extensions/worktrees/extension.gleam", "sessions"),
]
