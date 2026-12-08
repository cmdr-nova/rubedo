//// Outbound routing is local to the calling process, not inherited by children.

import albedo_bytes/term
import albedo_env
import albedo_http
import albedo_http/route.{type Route, Direct}
import albedo_http/tls
import albedo_model_stream/http
import albedo_protect
import albedo_sdk/host_resources
import albedo_sdk/network.{type Service}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

const key = "albedo_network_route"

/// The current process route, or Direct outside a scope.
pub fn current() -> Route {
  let route = get(key)
  case route == atom.to_dynamic(atom.create("undefined")) {
    True -> Direct
    False -> unsafe_route(route)
  }
}

/// Options for a streaming connection this process opens: its current route,
/// verified against albedo's trusted roots.
pub fn connection_options() -> albedo_http.Options {
  albedo_http.Options(
    ..albedo_http.options(),
    route: current(),
    trust: tls.Roots(host_resources.trusted_roots),
  )
}

/// How a provider request this process sends goes out: `connection_options`,
/// and the budget cap `ALBEDO_PROVIDER_TIMEOUT_MS` sets, so tests reach a
/// provider timeout in seconds. Build it in the process that sends.
pub fn transport() -> http.Transport {
  http.Transport(
    options: connection_options(),
    budget_cap: provider_timeout_cap(),
  )
}

/// A positive `ALBEDO_PROVIDER_TIMEOUT_MS`, in ms.
fn provider_timeout_cap() -> Option(Int) {
  case option.map(albedo_env.lookup("ALBEDO_PROVIDER_TIMEOUT_MS"), int.parse) {
    Some(Ok(cap)) if cap > 0 -> Some(cap)
    _ -> None
  }
}

/// Restore the outer route on return or exception. Spawned workers do not
/// inherit it; wrap their function with `carried`.
pub fn with_route(route: Route, run: fn() -> value) -> value {
  let previous = put(key, term.to_dynamic(route))
  albedo_protect.finally(run, fn() {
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
/// It is also the `carry` for `albedo_process/parallel.map_carrying`.
pub fn carried(run: fn() -> value) -> fn() -> value {
  let route = current()
  fn() { with_route(route, run) }
}

@external(erlang, "erlang", "get")
fn get(key: String) -> Dynamic

@external(erlang, "erlang", "put")
fn put(key: String, value: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_route(value: Dynamic) -> Route
