//// A finished job or cell's notice as the kernel posts it: under a key the
//// kernel chose, so it can withdraw the notice by that key once the result is
//// read. Both the `jobs` and the `cells` routes take this shape.

import albedo/daemon/store
import albedo/harness/sdk/input
import albedo/harness/sdk/letter
import gleam/dynamic/decode
import gleam/list
import gleam/result

/// `{key, display, text}` as an input from `origin` to `session`, read once
/// the running turn ends.
pub fn posted_decoder(
  session: String,
  origin: String,
) -> decode.Decoder(input.Input) {
  use key <- decode.field("key", decode.string)
  use display <- decode.field("display", decode.string)
  use text <- decode.field("text", decode.string)
  decode.success(input.Input(
    session,
    input.Daemon(origin),
    letter.Job,
    text,
    display,
    letter.AfterTurn,
    input.Once(key),
  ))
}

pub fn keys_decoder() -> decode.Decoder(List(String)) {
  decode.field("keys", decode.list(decode.string), decode.success)
}

/// Withdraws the notices posted under `keys` that still wait.
pub fn withdraw(
  db: store.Store,
  session: String,
  keys: List(String),
) -> Result(Nil, String) {
  list.try_each(keys, fn(key) {
    input.withdraw(db, session, key) |> result.replace(Nil)
  })
}
