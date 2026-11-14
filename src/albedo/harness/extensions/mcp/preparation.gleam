//// MCP preparation sequencing. Clients and connectors remain native resource
//// authorities; a prepared bundle is published only after composition adoption.

import albedo/harness/capabilities
import albedo/harness/extensions/mcp/catalogue
import albedo/harness/extensions/mcp/servers
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Server

pub type Connector

pub type Owners

pub type Preferences =
  capabilities.Preferences

pub type Catalogue =
  #(List(catalogue.Operation), catalogue.Summary)

pub type Save =
  fn(String, String, BitArray) -> Nil

pub type Cache =
  #(fn(String, String) -> Option(BitArray), Save)

pub type Start {
  Check(Catalogue, String, Save)
  Connected(Server, String, Save)
}

pub type Joined =
  #(String, Dynamic, Dynamic, Catalogue, Start)

pub type Failure {
  Unavailable
  NeedsSignIn(String)
  Invalid(String)
}

pub type Offline =
  #(String, Dynamic, Failure)

/// Cached catalogues defer transport startup to the connector. Cold discovery
/// must finish and save before its client can enter the bundle.
pub fn join(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  cache: Cache,
  owners: Owners,
  connect: fn(String, Dynamic, Dynamic, Owners) ->
    Result(#(Server, Catalogue), Failure),
) -> Result(Joined, Failure) {
  let fingerprint = servers.fingerprint(config, secrets)
  case catalogue.saved(cache.0(name, fingerprint)) {
    Some(catalogue) ->
      Ok(#(
        name,
        config,
        secrets,
        catalogue,
        Check(catalogue, fingerprint, cache.1),
      ))
    None -> {
      use #(server, catalogue) <- result.try(connect(
        name,
        config,
        secrets,
        owners,
      ))
      use _ <- result.try(save_cold(
        server,
        name,
        fingerprint,
        catalogue,
        cache.1,
      ))
      Ok(#(
        name,
        config,
        secrets,
        catalogue,
        Connected(server, fingerprint, cache.1),
      ))
    }
  }
}

/// Editor bundles are all-or-nothing, using the captured overlay's callbacks.
pub fn overlay(
  candidates: List(#(String, Dynamic, Dynamic)),
  joined: List(Joined),
  cache: Cache,
  owners: Owners,
  join: fn(String, Dynamic, Dynamic, Cache, Owners) -> Result(Joined, Failure),
) -> Result(List(Joined), String) {
  case candidates {
    [] -> Ok(list.reverse(joined))
    [#(name, config, secrets), ..rest] -> {
      case join(name, config, secrets, cache, owners) {
        Ok(server) -> overlay(rest, [server, ..joined], cache, owners, join)
        Error(Invalid(_)) -> {
          close_joined(joined)
          Error("editor MCP servers are invalid")
        }
        Error(_) -> {
          close_joined(joined)
          Error("editor MCP server " <> name <> " did not start")
        }
      }
    }
  }
}

pub fn configured(
  candidates: List(#(String, Dynamic)),
  preferences: Preferences,
  cache: Cache,
  owners: Owners,
) -> Result(#(List(Joined), List(Offline)), String) {
  configured_loop(candidates, [], [], preferences, cache, owners)
}

fn configured_loop(
  candidates: List(#(String, Dynamic)),
  joined: List(Joined),
  offline: List(Offline),
  preferences: Preferences,
  cache: Cache,
  owners: Owners,
) -> Result(#(List(Joined), List(Offline)), String) {
  case candidates {
    [] -> Ok(#(list.reverse(joined), list.reverse(offline)))
    [#(name, config), ..rest] -> {
      let attempt = case selected(name, config, preferences) {
        Ok(False) -> Ok(None)
        Ok(True) ->
          configured_join(name, config, cache, owners) |> result.map(Some)
        Error(reason) -> Error(Invalid(reason))
      }
      case attempt {
        Ok(None) ->
          configured_loop(rest, joined, offline, preferences, cache, owners)
        Ok(Some(server)) ->
          configured_loop(
            rest,
            [server, ..joined],
            offline,
            preferences,
            cache,
            owners,
          )
        Error(Invalid(reason)) -> {
          close_joined(joined)
          Error(reason)
        }
        Error(failure) ->
          configured_loop(
            rest,
            joined,
            [#(name, config, failure), ..offline],
            preferences,
            cache,
            owners,
          )
      }
    }
  }
}

/// Validate the complete catalogue before allocating watcher or connectors.
pub fn describe(
  joined: List(Joined),
  offline: List(Offline),
  label: String,
) -> Result(
  #(List(catalogue.Operation), String, List(String), List(String)),
  String,
) {
  let catalogues =
    list.map(joined, fn(server) { #(server.0, server.3.0, server.3.1) })
  let operations = list.flat_map(catalogues, fn(server) { server.1 })
  case catalogue.valid(operations) {
    False -> {
      close_joined(joined)
      Error("MCP catalogue is too large or ambiguous")
    }
    True -> {
      let sign_in =
        list.filter_map(offline, fn(server) {
          case server.2 {
            NeedsSignIn(reason) -> Ok(#(server.0, reason))
            _ -> Error(Nil)
          }
        })
      let context =
        list.append(
          catalogue.catalogue_context(label, catalogues),
          list.map(sign_in, fn(server) {
            "MCP server '"
            <> server.0
            <> "' needs the user to sign in ("
            <> server.1
            <> "); its tools join once they sign in from the MCP settings."
          }),
        )
        |> string.join("\n")
      let unavailable =
        list.filter_map(offline, fn(server) {
          case server.2 {
            NeedsSignIn(_) -> Error(Nil)
            _ -> Ok(server.0)
          }
        })
      Ok(#(
        operations,
        context,
        unavailable,
        list.map(sign_in, fn(server) { server.0 }),
      ))
    }
  }
}

/// Each successful link has acknowledged ownership of its cold client. On
/// failure close those connectors and all clients still awaiting transfer.
pub fn links(
  joined: List(Joined),
  link: fn(Joined) -> Result(Connector, String),
  close: fn(List(Connector)) -> Nil,
) -> Result(List(Connector), String) {
  link_loop(joined, [], link, close)
}

fn link_loop(
  joined: List(Joined),
  linked: List(Connector),
  link: fn(Joined) -> Result(Connector, String),
  close: fn(List(Connector)) -> Nil,
) -> Result(List(Connector), String) {
  case joined {
    [] -> Ok(list.reverse(linked))
    [server, ..rest] ->
      case link(server) {
        Ok(connector) -> link_loop(rest, [connector, ..linked], link, close)
        Error(reason) -> {
          close(linked)
          close_joined(joined)
          Error(reason)
        }
      }
  }
}

@external(erlang, "albedo_mcp", "preparation_save")
fn save_cold(
  server: Server,
  name: String,
  fingerprint: String,
  catalogue: Catalogue,
  save: Save,
) -> Result(Nil, Failure)

@external(erlang, "albedo_mcp", "preparation_configured_join")
fn configured_join(
  name: String,
  config: Dynamic,
  cache: Cache,
  owners: Owners,
) -> Result(Joined, Failure)

/// Whether a configured server joins this session: enabled in its settings
/// and not turned off among the session's capability choices.
fn selected(
  name: String,
  config: Dynamic,
  preferences: Preferences,
) -> Result(Bool, String) {
  case decode.run(config, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> Error("MCP configuration is invalid")
    Ok(_) -> {
      let enabled =
        decode.run(config, decode.at(["enabled"], decode.dynamic))
        |> result.unwrap(dynamic.bool(True))
        |> decode.run(decode.bool)
      case enabled, capabilities.enabled(preferences, "mcp", name) {
        Ok(True), Ok(True) -> Ok(True)
        Ok(False), _ -> Ok(False)
        _, Ok(False) -> Ok(False)
        _, Error(reason) -> Error(reason)
        Error(_), Ok(True) -> Error("MCP configuration is invalid")
      }
    }
  }
}

@external(erlang, "albedo_mcp", "close_joined")
fn close_joined(joined: List(Joined)) -> Nil
