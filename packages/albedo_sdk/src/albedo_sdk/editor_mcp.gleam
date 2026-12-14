//// Editor-supplied MCP configuration and revision-bound catalogue access.
//// Environment and header values are literal secrets and must remain in memory.

import albedo_bytes/scalars
import albedo_sdk/mcp_check
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/uri

pub type EnvVariable {
  EnvVariable(name: String, value: String)
}

pub type Header {
  Header(name: String, value: String)
}

/// A server an editor asks the session to use.
pub type McpServer {
  McpServer(
    name: String,
    command: String,
    args: List(String),
    env: List(EnvVariable),
  )
  HttpServer(name: String, url: String, headers: List(Header))
}

/// What starts the sign-in provider of an editor's HTTP server.
pub const sign_in_prefix = "mcp-editor:"

/// The longest URL an editor's HTTP server may have, in bytes, at attach and
/// at sign-in alike.
pub const max_url_bytes = 2048

/// What clients and the session are shown of an HTTP server's URL: its
/// lowercase scheme, host and port, an IPv6 host in brackets, at most 256
/// scalars, never its path, query or user information. None without a host.
pub fn origin(url: String) -> Option(String) {
  case uri.parse(url) {
    Ok(uri.Uri(scheme: Some(scheme), host: Some(host), port:, ..))
      if host != ""
    -> {
      let host = case string.contains(host, ":") {
        True -> "[" <> string.lowercase(host) <> "]"
        False -> string.lowercase(host)
      }
      let port = case port {
        Some(port) -> ":" <> int.to_string(port)
        None -> ""
      }
      Some(scalars.take(string.lowercase(scheme) <> "://" <> host <> port, 256))
    }
    _ -> None
  }
}

/// A server a session's editor supplies, with the keyed fingerprint of its
/// endpoint: its url, or its command and arguments, with the names of its
/// headers or environment variables but none of their values. A record that
/// outlives the overlay keeps `endpoint`, never the server.
pub type Supplied {
  Supplied(server: McpServer, endpoint: String)
}

/// The servers a session's editor supplies now, by session id: None while
/// the daemon holds no overlay for the session, as after a restart until its
/// editor attaches again.
pub type Servers =
  fn(String) -> Option(List(Supplied))

/// The servers of a host that runs no ACP sessions: none for any session.
pub fn no_servers() -> Servers {
  fn(_) { None }
}

/// Each tuple is a server name, configuration fingerprint and encoded catalogue.
pub type Catalogues =
  List(#(String, String, BitArray))

/// What a 401 from an editor server asked for: where its protected resource
/// metadata is and the scope it named. It lives in memory with the overlay
/// and is never written anywhere; a later 401 replaces it.
pub type Challenge {
  Challenge(resource_metadata: Option(String), scope: Option(String))
}

/// An editor server's sign-in to start: the session's workspace and the
/// server's URL, which together are the sign-in's identity, and the last
/// challenge the overlay holds for it.
pub type SignInTarget {
  SignInTarget(workspace: String, url: String, challenge: Option(Challenge))
}

/// Why one of the overlay's servers did not open when the session prepared.
pub type Unopened {
  /// It asks for a sign-in, and why.
  NeedsSignIn(reason: String)
  /// It did not connect: the kind and the reason the session's warning gives.
  Unavailable(failure: mcp_check.Failure)
}

/// A captured overlay. The host closes these operations over the accepted
/// revision, so a client cannot publish a catalogue into a replacement overlay.
/// `report` takes, after each preparation, the servers that did not open,
/// each with why; every other server of the overlay opened. `challenged`
/// keeps the last challenge a server answered with.
pub type Overlay {
  Overlay(
    servers: List(McpServer),
    lookup: fn(String, String) -> Option(BitArray),
    save: fn(String, String, BitArray) -> Nil,
    report: fn(List(#(String, Unopened))) -> Nil,
    challenged: fn(String, Challenge) -> Nil,
  )
}
