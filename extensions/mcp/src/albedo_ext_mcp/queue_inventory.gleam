//// Durable event work and standing listener configuration, not a remote
//// completion proof. Channel/resource worker buffers remain unobserved.

import albedo_clock
import albedo_ext_mcp/events_manager
import albedo_ext_mcp/generated/sql/events_sql
import albedo_sdk/release_queue
import albedo_sdk/storage
import gleam/option.{None}
import gleam/result

pub fn snapshot(
  db: storage.Storage,
  manager: events_manager.Manager,
) -> Result(release_queue.Snapshot, String) {
  use runtime <- result.try(events_manager.inventory(manager))
  use rows <- result.try(
    storage.reading(db, fn(conn) {
      events_sql.release_counts(conn, albedo_clock.system_ms())
    }),
  )
  case rows {
    [row] ->
      Ok(release_queue.Snapshot(
        None,
        runtime,
        [
          #("event_subscriptions", row.event_subscriptions),
          #("pending_batches", row.pending_batches),
          #("due_polls", row.due_polls),
          #("paused_events", row.paused_events),
          #("truncated_events", row.truncated_events),
          #("channel_subscriptions", row.channel_subscriptions),
          #("resource_subscriptions", row.resource_subscriptions),
        ],
        False,
      ))
    _ -> Error("MCP queue inventory did not return one row")
  }
}
