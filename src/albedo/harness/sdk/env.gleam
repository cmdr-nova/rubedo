//// Process environment access for extensions.
////
//// Read a variable when it is needed, not when an extension is declared:
//// declarations are cached in sealed builds, so a value read there would be
//// frozen into the build.

import gleam/erlang/charlist.{type Charlist}

/// The value of environment variable `name`, or `""` when it is unset.
pub fn get(name: String) -> String {
  getenv(charlist.from_string(name), charlist.from_string(""))
  |> charlist.to_string
}

@external(erlang, "os", "getenv")
fn getenv(name: Charlist, default: Charlist) -> Charlist
