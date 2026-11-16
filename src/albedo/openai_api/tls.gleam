//// The roots an HTTPS server's certificate must chain to. The caller
//// chooses them and passes them to `transport.open`; the transport reads
//// them only when it opens an HTTPS connection.

import gleam/dynamic.{type Dynamic}

pub type Trust {
  /// OTP's trusted store, as `public_key:cacerts_get/0` reads it.
  SystemRoots
  /// The roots `roots` returns, as `public_key:cacerts_get/0` records or DER
  /// binaries, read each time an HTTPS connection is opened.
  Roots(roots: fn() -> List(Dynamic))
}

/// The roots a connection verifies its server against.
pub fn roots(trust: Trust) -> List(Dynamic) {
  case trust {
    SystemRoots -> cacerts_get()
    Roots(roots) -> roots()
  }
}

@external(erlang, "public_key", "cacerts_get")
fn cacerts_get() -> List(Dynamic)
