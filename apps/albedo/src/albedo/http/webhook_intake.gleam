//// The port the daemon's webhook intake listener holds. The server records it
//// once the listener binds and forgets it when the listener gives up, and the
//// host passes `port` to extensions as `extension.Daemon.intake_port` and
//// `extension.Preparation.intake_port`, and through host and command contexts.

import albedo_sdk/webhook_address
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/option.{type Option, None, Some}
import gleam/result

/// Record the bound intake port. Only the server calls this.
pub fn publish(port: Int) -> Nil {
  put(key(), port)
  Nil
}

/// Forget the intake port. After the intake stops, webhooks show no url until
/// the daemon restarts.
pub fn clear() -> Nil {
  erase(key())
  Nil
}

/// The bound intake port, or `Error(Nil)` while none is bound, as before the
/// listener starts, after it stops, or in a unit test.
pub fn port() -> Result(Int, Nil) {
  get(key(), dynamic.nil())
  |> decode.run(decode.int)
  |> result.replace_error(Nil)
}

/// The address senders reach `path` at on the intake listener, or `None`
/// while none is bound. Transfer bindings receive it as `intake_url`.
pub fn url(path: String) -> Option(String) {
  case port() {
    Ok(port) -> Some(webhook_address.origin(port) <> path)
    Error(Nil) -> None
  }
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
