//// A session's prepared MCP servers: their catalogue, one connector per
//// joined server, and the watcher. Preparation returns the bundle unadopted;
//// the composition adopts it from the runtime and closes it when the
//// contribution closes. See robot-docs/mcp.md.

import albedo/harness/extensions/mcp/catalogue
import albedo/harness/extensions/mcp/client
import albedo/harness/extensions/mcp/connection.{type Link}
import albedo/harness/extensions/mcp/dispatch
import albedo/harness/extensions/mcp/endpoint.{type Seams}
import albedo/harness/extensions/mcp/owned
import albedo/harness/extensions/mcp/preparation.{type Joined}
import albedo/harness/extensions/mcp/secrets
import albedo/harness/extensions/mcp/servers
import albedo/harness/extensions/mcp/watcher.{type Watcher}
import albedo/harness/sdk/capabilities
import albedo/harness/sdk/editor_mcp
import albedo/harness/sdk/extension
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage
import albedo_clock
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub opaque type Bundle {
  Bundle(
    links: List(Link),
    operations: List(catalogue.Operation),
    offline: List(String),
    sign_in: List(String),
    watcher: Watcher,
    context: String,
  )
}

/// What adoption and close need: the processes, not the catalogue, since
/// each closure is copied into every process that holds it.
pub opaque type Closer {
  Closer(links: List(Link), watcher: Watcher)
}

pub type Lookup =
  fn(String, String) -> Option(BitArray)

const invalid_configuration = "MCP configuration is invalid"

const invalid_overlay = "editor MCP servers are invalid"

/// Configured servers for one session. `lookup(name, fingerprint)` answers a
/// server's last saved catalogue and `save(name, fingerprint, catalogue)`
/// replaces it. A server with a saved catalogue is advertised from it at
/// once and dials in the background; one without connects here, since
/// nothing else can say what it offers.
pub fn prepare(
  config: String,
  scope: storage.Storage,
  session: String,
  lookup: Lookup,
  save: preparation.Save,
  owner: extension.PreparationOwner,
) -> Result(Bundle, String) {
  use <- guarded(invalid_configuration)
  use #(candidates, retry) <- result.try(
    servers.configured_candidates(config)
    |> result.replace_error(invalid_configuration),
  )
  let selection = case candidates {
    [] -> None
    _ -> Some(#(scope, session))
  }
  use preferences <- result.try(capabilities.load(settings.home(), selection))
  let seams = endpoint.seams()
  use #(joined, offline) <- result.try(
    preparation.configured(
      candidates,
      preferences,
      #(lookup, save),
      endpoint.Preparing(owner),
      fn(name, config, cache, owners) {
        configured_join(name, config, cache, owners, seams)
      },
    ),
  )
  finish(
    joined,
    offline,
    retry,
    "Configured MCP servers",
    owner,
    seams,
    invalid_configuration,
  )
}

/// An editor's servers for one session (see robot-docs/acp.md). Every one
/// must start and answer discovery, or none is kept: unlike configured
/// servers, a partial overlay is a failure. `env` values are literal and
/// stay in memory, passed through the same secrets map creds.json fills.
pub fn prepare_overlay(
  servers: String,
  workspace: String,
  lookup: Lookup,
  save: preparation.Save,
  owner: extension.PreparationOwner,
) -> Result(Bundle, String) {
  prepare_overlay_with(
    endpoint.seams(),
    servers,
    workspace,
    lookup,
    save,
    owner,
  )
}

/// `prepare_overlay` with the lifecycle seams the ownership tests hold.
pub fn prepare_overlay_with(
  seams: Seams,
  servers: String,
  workspace: String,
  lookup: Lookup,
  save: preparation.Save,
  owner: extension.PreparationOwner,
) -> Result(Bundle, String) {
  use <- guarded(invalid_overlay)
  use candidates <- result.try(
    servers.overlay_candidates(servers, workspace)
    |> result.replace_error(invalid_overlay),
  )
  use joined <- result.try(
    preparation.overlay(
      candidates,
      [],
      #(lookup, save),
      endpoint.Preparing(owner),
      fn(name, config, secrets, cache, owners) {
        join(name, config, secrets, cache, owners, seams)
      },
    ),
  )
  finish(
    joined,
    [],
    servers.default_retry(),
    "The editor's MCP servers",
    owner,
    seams,
    invalid_overlay,
  )
}

/// Probes with no saved catalogue or global writes. A rejected candidate
/// owns no cache entries, and every connection closes before this returns.
pub fn probe_overlay(
  servers: String,
  workspace: String,
) -> Result(editor_mcp.Catalogues, String) {
  use <- guarded(invalid_overlay)
  use candidates <- result.try(
    servers.overlay_candidates(servers, workspace)
    |> result.replace_error(invalid_overlay),
  )
  let seams = endpoint.seams()
  use joined <- result.try(
    preparation.overlay(
      candidates,
      [],
      #(fn(_, _) { None }, fn(_, _, _) { Nil }),
      endpoint.Owner(process.self()),
      fn(name, config, secrets, cache, owners) {
        join(name, config, secrets, cache, owners, seams)
      },
    ),
  )
  let catalogues =
    albedo_protect.attempt(fn() {
      list.map(joined, fn(server) {
        let #(name, config, secrets, found, _) = server
        #(name, servers.fingerprint(config, secrets), catalogue.encode(found))
      })
    })
  preparation.close_joined(joined)
  result.replace_error(catalogues, invalid_overlay)
}

/// Settings' connection check. A server that asks for a sign-in is saved,
/// so the user can sign in to it.
pub fn check_candidate(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
) -> Result(Nil, String) {
  case decode.run(config, decode.at(["enabled"], decode.bool)) {
    Ok(False) -> Ok(Nil)
    _ ->
      case
        endpoint.open(name, config, secrets, endpoint.Owner(process.self()))
      {
        Ok(server) -> {
          endpoint.close(server)
          Ok(Nil)
        }
        Error(endpoint.SignIn(_)) -> Ok(Nil)
        Error(endpoint.Unreachable) -> Error(dispatch.unavailable(name))
      }
  }
}

/// A crash anywhere in preparation is the preparation's invalid message.
fn guarded(
  message: String,
  run: fn() -> Result(value, String),
) -> Result(value, String) {
  albedo_protect.attempt(run) |> result.unwrap(Error(message))
}

fn configured_join(
  name: String,
  config: Dynamic,
  cache: preparation.Cache,
  owners: endpoint.Owners,
  seams: Seams,
) -> Result(Joined, preparation.Failure) {
  let joined =
    albedo_protect.attempt(fn() {
      case servers.valid_name(name) {
        False -> Error(preparation.Invalid("MCP server name is invalid"))
        True ->
          case secrets.server(name) {
            Error(reason) -> Error(preparation.Invalid(reason))
            Ok(secrets) -> join(name, config, secrets, cache, owners, seams)
          }
      }
    })
  result.unwrap(joined, Error(preparation.Invalid(invalid_configuration)))
}

/// A joined server is its catalogue and how its connector starts: from the
/// client this preparation connected, or by dialling to check a saved one.
fn join(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  cache: preparation.Cache,
  owners: endpoint.Owners,
  seams: Seams,
) -> Result(Joined, preparation.Failure) {
  let connect = fn(name, config, secrets, owners) {
    endpoint.connect(name, config, secrets, owners, seams)
    |> result.map_error(fn(refusal) {
      case refusal {
        endpoint.Unreachable -> preparation.Unavailable
        endpoint.SignIn(reason) -> preparation.NeedsSignIn(reason)
      }
    })
  }
  albedo_protect.attempt(fn() {
    preparation.join(name, config, secrets, cache, owners, connect)
  })
  |> result.unwrap(Error(preparation.Invalid(invalid_configuration)))
}

fn finish(
  joined: List(Joined),
  offline: List(preparation.Offline),
  retry: Int,
  label: String,
  owner: extension.PreparationOwner,
  seams: Seams,
  invalid: String,
) -> Result(Bundle, String) {
  let offline =
    list.sort(offline, fn(left, right) { string.compare(left.0, right.0) })
  use #(operations, context, unavailable, sign_in) <- result.try(
    preparation.describe(joined, offline, label),
  )
  let offline = list.map(offline, fn(server) { #(server.0, server.1) })
  case watcher.start(owner, offline, retry) {
    Error(Nil) -> {
      preparation.close_joined(joined)
      Error(invalid)
    }
    Ok(watcher) -> {
      let link = fn(server: Joined) {
        let #(name, config, secrets, found, start) = server
        albedo_protect.attempt(fn() {
          seams.before_link(name)
          connection.start(
            name,
            config,
            secrets,
            found,
            start,
            watcher,
            owner,
            seams,
          )
        })
        |> result.unwrap(Error(Nil))
        |> result.replace_error("MCP connector did not start")
      }
      let close_links = fn(links) { close(Closer(links, watcher)) }
      case preparation.links(joined, link, close_links) {
        Ok(links) ->
          Ok(Bundle(links, operations, unavailable, sign_in, watcher, context))
        Error(_) -> Error(invalid)
      }
    }
  }
}

pub fn definitions(bundle: Bundle) -> String {
  catalogue.definitions(bundle.operations)
}

pub fn context(bundle: Bundle) -> String {
  bundle.context
}

/// The servers that were configured and enabled but could not be reached.
pub fn offline(bundle: Bundle) -> List(String) {
  bundle.offline
}

/// The servers left out because they need the user to sign in.
pub fn sign_in(bundle: Bundle) -> List(String) {
  bundle.sign_in
}

pub fn observer(bundle: Bundle) -> watcher.Observer {
  watcher.observer(bundle.watcher)
}

pub fn closer(bundle: Bundle) -> Closer {
  Closer(bundle.links, bundle.watcher)
}

/// The connectors and the watcher, for the ownership tests.
pub fn workers(closer: Closer) -> #(List(Link), Watcher) {
  #(closer.links, closer.watcher)
}

fn handles(closer: Closer) -> List(owned.Handle) {
  list.append(list.map(closer.links, connection.handle), [
    watcher.handle(closer.watcher),
  ])
}

/// Adopts every connector, then the watcher, for the calling runtime. The
/// first refusal stops adoption and is the answer.
pub fn adopt(closer: Closer) -> Result(Nil, String) {
  list.try_each(handles(closer), owned.adopt)
}

/// Stops the connectors and the watcher with one bounded wait. Idempotent.
pub fn close(closer: Closer) -> Nil {
  owned.close(handles(closer))
}

/// Calls one advertised operation with `arguments`, a JSON object's text,
/// and answers the server's result as JSON.
pub fn call(
  bundle: Bundle,
  advertised: String,
  arguments: String,
) -> Result(String, String) {
  let found = {
    use operation <- result.try(catalogue.find(bundle.operations, advertised))
    use link <- result.map(
      list.find(bundle.links, fn(link) {
        connection.name(link) == operation.server
      }),
    )
    #(operation, link)
  }
  case found {
    Error(Nil) -> Error("MCP tool is unavailable")
    Ok(#(operation, link)) ->
      albedo_protect.attempt(fn() { call_link(link, operation, arguments) })
      |> result.unwrap(Error("MCP request failed before dispatch"))
  }
}

fn call_link(
  link: Link,
  operation: catalogue.Operation,
  arguments: String,
) -> Result(String, String) {
  let name = connection.name(link)
  let decoded =
    json.parse(arguments, decode.dynamic)
    |> result.replace_error(Nil)
    |> result.try(fn(value) {
      decode.run(value, decode.dict(decode.dynamic, decode.dynamic))
      |> result.replace(value)
      |> result.replace_error(Nil)
    })
  case decoded {
    Error(Nil) -> Error("MCP request failed before dispatch")
    Ok(arguments) ->
      case connection.request(link) {
        connection.Available(server) ->
          case timed_dispatch(operation, server, arguments) {
            Ok(value) -> dispatch.encode_result(value)
            Error(client.Timeout) ->
              Error(
                "MCP request timed out; outcome unknown. Inspect effects before any retry.",
              )
            Error(client.Unauthorized(reason)) ->
              Error(dispatch.needs_sign_in(name, reason))
            Error(_) ->
              Error(
                "MCP request failed; outcome unknown. Inspect effects before any retry.",
              )
          }
        connection.NeedsSignIn(reason) ->
          Error(dispatch.needs_sign_in(name, reason))
        connection.Unavailable -> Error(dispatch.unavailable(name))
      }
  }
}

/// Runs the call in a worker this caller kills at the operation's deadline,
/// closing the server's client with it: a request the server never answered
/// leaves its connection in an unknown state.
fn timed_dispatch(
  operation: catalogue.Operation,
  server: endpoint.Endpoint,
  arguments: Dynamic,
) -> Result(Dynamic, client.Failure) {
  let results = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      albedo_protect.attempt(fn() {
        dispatch.dispatch(operation, server.client, arguments)
      })
      |> result.unwrap(Error(lost))
      |> process.send(results, _)
    })
  let monitor = process.monitor(worker)
  let outcome =
    process.new_selector()
    |> process.select_map(results, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(albedo_clock.delay_ms(operation.timeout + 250))
  case outcome {
    Ok(Ok(result)) -> {
      process.demonitor_process(monitor)
      result
    }
    Ok(Error(Nil)) -> Error(lost)
    Error(Nil) -> {
      process.kill(worker)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(albedo_clock.delay_ms(100))
      process.demonitor_process(monitor)
      let _ = process.receive(results, 0)
      endpoint.close(server)
      Error(client.Timeout)
    }
  }
}

const lost = client.Lost("the MCP call worker exited")
