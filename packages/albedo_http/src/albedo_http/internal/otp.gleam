//// OTP arguments shared by the streaming and buffered clients.

import gleam/dynamic.{type Dynamic}

@internal
pub type Application {
  Inets
  Ssl
}

@internal
pub type Verification {
  VerifyPeer
}

@internal
pub type Protocol {
  Https
}

@internal
pub type PacketMode {
  Raw
}

@external(erlang, "application", "ensure_all_started")
@internal
pub fn ensure_all_started(application: Application) -> Result(Dynamic, Dynamic)

@external(erlang, "public_key", "pkix_verify_hostname_match_fun")
@internal
pub fn pkix_verify_hostname_match_fun(protocol: Protocol) -> Dynamic
