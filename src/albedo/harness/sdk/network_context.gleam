//// Outbound routing is local to the calling process, not inherited by children.

import albedo/harness/sdk/network.{type Route, type Service, Direct}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/result

const key = "albedo_network_route"

/// The current process route, or Direct outside a scope.
pub fn current() -> Route {
  let route = get(key)
  case route == atom.to_dynamic(atom.create("undefined")) {
    True -> Direct
    False -> coerce(route)
  }
}

/// Restore the outer route on return or exception. Spawned workers do not
/// inherit it; wrap their function with `carried`.
pub fn with_route(route: Route, run: fn() -> value) -> value {
  let previous = put(key, coerce(route))
  run_then(run, fn() {
    put(key, previous)
    Nil
  })
}

/// Run under the route `service` selects, failing when it cannot be read.
pub fn routed(
  service: Service,
  run: fn() -> Result(value, String),
) -> Result(value, String) {
  use route <- result.try(network.resolve(service))
  with_route(route, run)
}

/// `run` under the caller's current route, for a process the caller spawns.
pub fn carried(run: fn() -> value) -> fn() -> value {
  let route = current()
  fn() { with_route(route, run) }
}

@external(erlang, "erlang", "get")
fn get(key: String) -> Dynamic

@external(erlang, "erlang", "put")
fn put(key: String, value: Dynamic) -> Dynamic

@external(erlang, "albedo_lock", "run_then")
fn run_then(run: fn() -> value, after: fn() -> Nil) -> value

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
