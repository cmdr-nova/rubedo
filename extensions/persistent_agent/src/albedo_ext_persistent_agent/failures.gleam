//// Merges that came back unusable, so the next fold does not ask for the
//// same one again. A record names its batch by node ids, which only this
//// daemon's graph gives, so it stays behind when the session moves, and a
//// moved session tries each batch once more.

import albedo_ext_persistent_agent/generated/sql/failures_sql
import albedo_sdk/storage
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The tables persistent-agent creates.
pub const tables = ["persistent_agent_failed_merge"]

/// How long a batch that failed waits before a fold tries it again.
pub const backoff_ms = 86_400_000

/// Records that the merge of `nodes` failed at `now`, and forgets the
/// session's records whose backoff is over.
pub fn record(
  store: storage.Storage,
  session: String,
  nodes: List(Int),
  now: Int,
) -> Result(Nil, String) {
  use _ <- result.try(
    storage.writing(store, failures_sql.delete_expired_failures(
      db: _,
      session: session,
      cutoff_ms: now - backoff_ms,
    )),
  )
  storage.writing(store, failures_sql.upsert_merge_failure(
    db: _,
    session: session,
    nodes_key: key(nodes),
    now: now,
  ))
}

/// The batches of `session` whose merge failed within the backoff of `now`.
pub fn recent(
  store: storage.Storage,
  session: String,
  now: Int,
) -> Result(List(List(Int)), String) {
  storage.reading(store, failures_sql.recent(
    db: _,
    session: session,
    cutoff_ms: now - backoff_ms,
  ))
  |> result.map(
    list.map(_, fn(nodes) {
      string.split(nodes, ",") |> list.filter_map(int.parse)
    }),
  )
}

fn key(nodes: List(Int)) -> String {
  nodes |> list.map(int.to_string) |> string.join(",")
}
