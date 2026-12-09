//// Recorded OTP module names for cold and standby boot. The recorder emits
//// Erlang literals because module atoms can include characters such as @.

import gleam/erlang/atom.{type Atom}

@external(erlang, "albedo_boot_manifest", "ready")
pub fn ready() -> List(Atom)

@external(erlang, "albedo_boot_manifest", "warm")
pub fn warm() -> List(Atom)
