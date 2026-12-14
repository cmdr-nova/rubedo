//// Editor-supplied MCP configuration and revision-bound catalogue access.
//// Environment and header values are literal secrets and must remain in memory.

import gleam/option.{type Option, None}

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

/// A captured overlay. The host closes these operations over the accepted
/// revision, so a client cannot publish a catalogue into a replacement overlay.
pub type Overlay {
  Overlay(
    servers: List(McpServer),
    lookup: fn(String, String) -> Option(BitArray),
    save: fn(String, String, BitArray) -> Nil,
  )
}
