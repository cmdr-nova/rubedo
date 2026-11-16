//// Merges that came back unusable, so the next fold does not ask for the
//// same one again. A record names its batch by node ids, which only this
//// daemon's graph gives, so it stays behind when the session moves, and a
//// moved session tries each batch once more.

import albedo/harness/sdk/storage
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// The tables persistent-agent creates.
pub const tables = ["persistent_agent_failed_merge"]

/// How long a batch that failed waits before a fold tries it again.
pub const backoff_ms = 86_400_000

const schema =
  "CREATE TABLE IF NOT EXISTS persistent_agent_failed_merge(session TEXT NOT NULL, nodes TEXT NOT NULL, failed_ms INTEGER NOT NULL, PRIMARY KEY(session, nodes));"

pub fn initialise(store: storage.Storage) -> Result(Nil, String) {
  storage.query(store, storage.exec(_, schema))
}

/// Deletes `session`'s records, inside the session delete's transaction.
pub fn forget(db: sqlight.Connection, session: String) -> Result(Nil, String) {
  storage.forget_session(db, ["persistent_agent_failed_merge"], session)
}

/// Records that the merge of `nodes` failed at `now`, and forgets the
/// session's records whose backoff is over.
pub fn record(
  store: storage.Storage,
  session: String,
  nodes: List(Int),
  now: Int,
) -> Result(Nil, String) {
  use _ <- result.try(
    storage.write(
      store,
      "DELETE FROM persistent_agent_failed_merge WHERE session=? AND failed_ms<?",
      [sqlight.text(session), sqlight.int(now - backoff_ms)],
    ),
  )
  storage.write(
    store,
    "INSERT INTO persistent_agent_failed_merge(session,nodes,failed_ms) VALUES(?,?,?) ON CONFLICT(session,nodes) DO UPDATE SET failed_ms=excluded.failed_ms",
    [sqlight.text(session), sqlight.text(key(nodes)), sqlight.int(now)],
  )
}

/// The batches of `session` whose merge failed within the backoff of `now`.
pub fn recent(
  store: storage.Storage,
  session: String,
  now: Int,
) -> Result(List(List(Int)), String) {
  storage.read(
    store,
    "SELECT nodes FROM persistent_agent_failed_merge WHERE session=? AND failed_ms>=?",
    [sqlight.text(session), sqlight.int(now - backoff_ms)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(
    list.map(_, fn(nodes) {
      string.split(nodes, ",") |> list.filter_map(int.parse)
    }),
  )
}

fn key(nodes: List(Int)) -> String {
  nodes |> list.map(int.to_string) |> string.join(",")
}
