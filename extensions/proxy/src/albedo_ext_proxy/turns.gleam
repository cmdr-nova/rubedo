//// The provider state of tool-calling turns the proxy answered, kept so a
//// later request that echoes a turn's first call id replays the turn's own
//// output (reasoning signatures, encrypted reasoning, item ids) to the
//// profile that produced it. Rows are keyed by an opaque token the call id
//// carries; a token no row answers replays portably.

import albedo_ext_proxy/generated/sql/turns_sql
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/result

/// The tables the proxy extension creates.
pub const tables = ["proxy_turns"]

/// A turn unused this long is deleted the next time a turn is saved: 30 days.
/// Replaying a turn counts as use.
pub const kept_seconds = 2_592_000

/// Replay refreshes a turn's last use at most this often, so a long
/// conversation does not rewrite every row it replays on every request.
const touch_seconds = 86_400

/// Saves a turn's state under `token`, and deletes the turns unused for
/// `kept_seconds`.
pub fn save(
  storage: storage.Storage,
  token: String,
  state: BitArray,
  now: Int,
) -> Result(Nil, String) {
  storage.writing(storage, fn(db) {
    use <- storage.transaction(db)
    use _ <- result.try(turns_sql.delete_unused(db:, cutoff: now - kept_seconds))
    turns_sql.insert_turn(db:, token:, state:, now:)
  })
}

/// The saved state of each token that has one, marking those turns used.
pub fn load(
  storage: storage.Storage,
  tokens: List(String),
  now: Int,
) -> Result(Dict(String, BitArray), String) {
  case tokens {
    [] -> Ok(dict.new())
    tokens -> {
      let tokens =
        json.array(list.unique(tokens), json.string) |> json.to_string
      storage.writing(storage, fn(db) {
        use <- storage.transaction(db)
        use rows <- result.try(turns_sql.turns_named(db:, tokens:))
        use _ <- result.map(turns_sql.touch_turns(
          db:,
          now:,
          tokens:,
          stale: now - touch_seconds,
        ))
        list.map(rows, fn(row) { #(row.token, row.state) }) |> dict.from_list
      })
    }
  }
}
