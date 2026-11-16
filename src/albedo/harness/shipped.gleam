//// Where albedo's shipped files are: the priv directory `sdk/priv` pinned at
//// boot. Unlike `sdk/priv`, a build without a priv directory has no
//// shipped files here, rather than a relative `priv` directory.

import albedo/harness/sdk/priv
import gleam/option.{type Option, None, Some}

/// `name` joined under the priv directory, when there is one.
pub fn path(name: String) -> Option(String) {
  case priv.directory() {
    Ok(dir) -> Some(join(dir, name))
    Error(Nil) -> None
  }
}

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String
