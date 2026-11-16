//// How an outbound connection reaches its server: directly, or through a
//// SOCKS5 or HTTP CONNECT proxy. The caller chooses the route and passes it
//// to `albedo_http.open`; nothing here reads settings or process state.

import gleam/int
import gleam/string

pub type Scheme {
  /// SOCKS5, resolving the destination's name locally.
  Socks5
  /// SOCKS5, sending the destination's name for the proxy to resolve.
  Socks5h
  /// An HTTP proxy's CONNECT tunnel, for HTTP and HTTPS destinations alike.
  HttpConnect
}

pub type Route {
  Direct
  Proxy(scheme: Scheme, host: String, port: Int)
}

/// `host:port`, with an IPv6 literal in brackets.
pub fn authority(host: String, port: Int) -> String {
  case string.contains(host, ":") {
    True -> "[" <> host <> "]:" <> int.to_string(port)
    False -> host <> ":" <> int.to_string(port)
  }
}
