//// Where albedo's shipped files are: the priv directory `albedo_priv` pinned
//// at boot. Unlike `sdk/priv`, a build without a priv directory has no
//// shipped files here, rather than a relative `priv` directory.

import albedo/harness/sdk/text
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}

/// `name` joined under the priv directory, when there is one.
pub fn path(name: String) -> Option(String) {
  case text.from_characters(native_dir()) {
    Ok(Some(dir)) -> Some(join(dir, name))
    _ -> None
  }
}

@external(erlang, "albedo_priv", "dir")
fn native_dir() -> Dynamic

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String
