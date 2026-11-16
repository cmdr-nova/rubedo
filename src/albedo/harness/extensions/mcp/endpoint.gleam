//// One opened MCP server: its client, call timeout and configuration.
//// Preparation, dial attempts, watcher probes and settings checks open one
//// here, and every owner closes it with the same bounded wait.

import albedo/harness/extensions/mcp/catalogue
import albedo/harness/extensions/mcp/client
import albedo/harness/extensions/mcp/secrets
import albedo/harness/extensions/mcp/servers
import albedo/harness/sdk/extension
import albedo/harness/sdk/log
import albedo_clock
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/result
import gleam/string

/// How long a close waits for a process to end before killing it, and then
/// for the kill.
pub const close_ms = 2500

pub type Endpoint {
  Endpoint(
    name: String,
    client: client.Client,
    call_timeout: Int,
    config: Dynamic,
  )
}

/// What a server offers: its operations and its summary.
pub type Catalogue =
  #(List(catalogue.Operation), catalogue.Summary)

/// Who a new client's lifetime follows.
pub type Owners {
  /// One process, such as a dial attempt or a probe.
  Owner(Pid)
  /// A cold client watches the preparer and the runtime until a connector
  /// takes it.
  Preparing(extension.PreparationOwner)
}

/// Why a server did not open.
pub type Refusal {
  Unreachable
  SignIn(reason: String)
}

/// The lifecycle's points the ownership tests hold or fail: discovery,
/// client ownership transfer, and each connector's start. Production uses
/// `seams()`.
pub type Seams {
  Seams(
    discover: fn(Endpoint) -> Result(Catalogue, Nil),
    transfer: fn(client.Client, Pid) -> Result(Nil, Nil),
    before_link: fn(String) -> Nil,
  )
}

pub fn seams() -> Seams {
  Seams(discover:, transfer: client.transfer, before_link: fn(_) { Nil })
}

/// Discovery through the catalogue's guarded entrypoint. A crash on a
/// malformed server value fails discovery.
pub fn discover(endpoint: Endpoint) -> Result(Catalogue, Nil) {
  catalogue.discover_guarded(
    endpoint.name,
    endpoint.client,
    endpoint.call_timeout,
    endpoint.config,
  )
}

pub fn pid(endpoint: Endpoint) -> Pid {
  client.pid(endpoint.client)
}

/// Starts `name`'s client for `owners`. Any failure to build its transport
/// is Unreachable.
pub fn open(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
) -> Result(Endpoint, Refusal) {
  albedo_protect.attempt(fn() { start(name, config, secrets, owners) })
  |> result.unwrap(Error(Unreachable))
}

fn start(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
) -> Result(Endpoint, Refusal) {
  use #(startup, call) <- result.try(
    servers.timeouts(config) |> result.replace_error(Unreachable),
  )
  use transport <- result.try(
    servers.transport(name, config, secrets)
    |> result.replace_error(Unreachable),
  )
  let started = case owners {
    Owner(owner) -> client.start(transport, startup, owner)
    Preparing(owner) ->
      client.start_owned(
        transport,
        startup,
        extension.preparer(owner),
        extension.runtime_owner(owner),
      )
  }
  case started {
    Ok(connection) -> Ok(Endpoint(name, connection, call, config))
    Error(client.NeedsSignIn(reason)) -> Error(SignIn(reason))
    Error(client.Unreachable(_)) -> Error(Unreachable)
  }
}

/// Starts the server and discovers what it offers. A server that does not
/// answer discovery is closed and Unreachable.
pub fn connect(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  owners: Owners,
  seams: Seams,
) -> Result(#(Endpoint, Catalogue), Refusal) {
  use endpoint <- result.try(open(name, config, secrets, owners))
  case seams.discover(endpoint) {
    Ok(catalogue) -> Ok(#(endpoint, catalogue))
    Error(Nil) -> {
      close(endpoint)
      Error(Unreachable)
    }
  }
}

/// Whether a configured server opens now, with its saved secrets. The
/// client is closed before this returns.
pub fn probe(name: String, config: Dynamic) -> Bool {
  case servers.valid_name(name), secrets.server(name) {
    True, Ok(secrets) ->
      case open(name, config, secrets, Owner(process.self())) {
        Ok(endpoint) -> {
          close(endpoint)
          True
        }
        Error(_) -> False
      }
    _, _ -> False
  }
}

/// Asks the client to close and waits for it to end, killing it after
/// `close_ms`. A client that outlives the kill too is logged.
pub fn close(endpoint: Endpoint) -> Nil {
  let pid = pid(endpoint)
  let monitor = process.monitor(pid)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  client.close(endpoint.client)
  case process.selector_receive(down, albedo_clock.delay_ms(close_ms)) {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      process.kill(pid)
      case process.selector_receive(down, albedo_clock.delay_ms(close_ms)) {
        Ok(Nil) -> Nil
        Error(Nil) ->
          log.error(
            "MCP client cleanup unconfirmed for " <> string.inspect(pid),
          )
      }
    }
  }
  process.demonitor_process(monitor)
}
