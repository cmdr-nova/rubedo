//// A finished job or cell's notice as the kernel posts it: under a key the
//// kernel chose, so it can withdraw the notice by that key once the result is
//// read. Both the `jobs` and the `cells` routes take this shape.
////
//// A kernel started before notice keys existed outlives a daemon upgrade and
//// still speaks the older protocol: it sends no key, keeps the key the daemon
//// answers, withdraws by `ids`, and asks which of those still wait.

import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

/// `{key, display, text}` as an input from `origin` to `session`. It joins a
/// running turn at its next step, where the model can still act on the
/// result, and starts a turn in a resting session. A notice without a key
/// gets a fresh one.
pub fn posted_decoder(
  session: String,
  origin: String,
) -> decode.Decoder(input.Input) {
  use key <- decode.optional_field("key", "", decode.string)
  use display <- decode.field("display", decode.string)
  use text <- decode.field("text", decode.string)
  let key = case key {
    "" -> mail.new_id()
    _ -> key
  }
  decode.success(input.Input(
    session,
    input.Daemon(origin),
    letter.Job,
    text,
    display,
    letter.Steer,
    input.Once(key),
  ))
}

/// Posts a decoded notice and answers its key.
pub fn post(
  inbox: input.Inbox,
  db: storage.Storage,
  notice: input.Input,
) -> Result(json.Json, String) {
  use _ <- result.map(
    inbox.post(db, notice) |> result.map_error(input.refused_text),
  )
  case notice.key {
    input.Once(key) | input.Filed(key, _) | input.Latest(key) ->
      json.string(key)
    input.Unkeyed -> json.null()
  }
}

/// `{keys}`, or `{ids}` from a kernel that predates keys.
pub fn keys_decoder() -> decode.Decoder(List(String)) {
  let keys = decode.list(decode.string)
  decode.one_of(decode.field("keys", keys, decode.success), [
    decode.field("ids", keys, decode.success),
  ])
}

/// Withdraws the notices posted under `keys` that still wait.
pub fn withdraw(
  inbox: input.Inbox,
  db: storage.Storage,
  session: String,
  keys: List(String),
) -> Result(Nil, String) {
  list.try_each(keys, fn(key) {
    inbox.withdraw(db, session, key) |> result.replace(Nil)
  })
}

/// Which of `keys` still wait, for a kernel that predates keys and asks.
pub fn waiting(
  inbox: input.Inbox,
  db: storage.Storage,
  session: String,
  keys: List(String),
) -> Result(json.Json, String) {
  inbox.waiting(db, session, keys)
  |> result.map(json.array(_, json.string))
}
