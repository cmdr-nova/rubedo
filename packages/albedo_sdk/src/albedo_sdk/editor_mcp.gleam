//// Editor-supplied MCP configuration and revision-bound catalogue access.
//// Environment and header values are literal secrets and must remain in memory.

import gleam/option.{type Option}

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
