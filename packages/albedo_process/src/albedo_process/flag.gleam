//// Flags in the calling process's dictionary. A flag lasts as long as the
//// process that set it, and no other process sees it. Use a key type the
//// caller owns, so flags from different callers cannot collide.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode

/// Sets the flag `key` for the calling process.
pub fn set(key: key) -> Nil {
  let _previous = put(key, True)
  Nil
}

/// Whether the calling process has set the flag `key`.
pub fn is_set(key: key) -> Bool {
  decode.run(get(key), decode.bool) == Ok(True)
}

/// Clears the flag `key` for the calling process, returning whether it was set.
pub fn clear(key: key) -> Bool {
  decode.run(erase(key), decode.bool) == Ok(True)
}

@external(erlang, "erlang", "put")
fn put(key: key, value: Bool) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: key) -> Dynamic

@external(erlang, "erlang", "erase")
fn erase(key: key) -> Dynamic
