//// The port the webhook intake listener bound, published once at boot so the
//// webhooks extension can show senders a url that reaches it.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/result

pub fn publish(port: Int) -> Nil {
  put(key(), port)
  Nil
}

/// After the intake stops, webhooks show no url until the daemon restarts.
pub fn clear() -> Nil {
  erase(key())
  Nil
}

/// The bound port; Error in a process with no intake listener, such as a
/// unit test.
pub fn port() -> Result(Int, Nil) {
  get(key(), dynamic.nil())
  |> decode.run(decode.int)
  |> result.replace_error(Nil)
}

fn key() -> Atom {
  atom.create("albedo_webhook_intake_port")
}

@external(erlang, "persistent_term", "put")
fn put(key: Atom, value: Int) -> Atom

@external(erlang, "persistent_term", "erase")
fn erase(key: Atom) -> Bool

@external(erlang, "persistent_term", "get")
fn get(key: Atom, default: Dynamic) -> Dynamic
