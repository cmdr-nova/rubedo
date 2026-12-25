//// Outbound routing is local to the calling process, not inherited by children.

import albedo_env
import albedo_http
import albedo_http/route.{type Route, Direct}
import albedo_http/tls
import albedo_model_stream/http
import albedo_process/local
import albedo_sdk/host_resources
import albedo_sdk/network.{type Service}
import albedo_sdk/release_operations
import gleam/erlang/process
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

fn route_key() -> local.Key(Nil, Route) {
  local.key("albedo_sdk/network_context", Nil)
}

/// The current process route, or Direct outside a scope.
pub fn current() -> Route {
  option.unwrap(local.get(route_key()), Direct)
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
/// inherit it automatically; use `spawn`, `spawn_unlinked`, or `carried`.
pub fn with_route(route: Route, run: fn() -> value) -> value {
  local.with_value(route_key(), route, run)
}

/// Run under the route `service` selects, failing when it cannot be read.
pub fn routed(
  service: Service,
  run: fn() -> Result(value, String),
) -> Result(value, String) {
  use route <- result.try(network.resolve(service))
  release_operations.run_result("extension", fn() { with_route(route, run) })
}

/// `run` under the caller's current route, for a process the caller spawns.
/// It is also the `carry` for `albedo_process/parallel.map_carrying`.
pub fn carried(run: fn() -> value) -> fn() -> value {
  let route = current()
  release_operations.carried(fn() { with_route(route, run) })
}

/// Spawn a linked process running `run` under the caller's current route.
pub fn spawn(run: fn() -> value) -> process.Pid {
  process.spawn(carried(run))
}

/// Spawn an unlinked process running `run` under the caller's current route.
pub fn spawn_unlinked(run: fn() -> value) -> process.Pid {
  process.spawn_unlinked(carried(run))
}

  /// Spawn a finite external job, acquiring its lease before the process exists.
pub fn spawn_tracked(
  kind: String,
  run: fn() -> Bool,
) -> Result(process.Pid, String) {
  let route = current()
  release_operations.spawn_tracked(kind, fn() { with_route(route, run) })
}
