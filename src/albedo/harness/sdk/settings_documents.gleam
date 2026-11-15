//// Whole settings documents under a home, such as `extensions.json` and
//// `creds.json`, for features that keep their own section of one. Reads and
//// group commits use the settings store, so a commit replaces its documents
//// together and recovers after a crash. Hold `with_lock` across a read and the
//// commit that depends on it.

import albedo/harness/sdk/settings_store
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/result

/// The JSON object saved as `file` under `home`, or an empty object when the
/// file is absent. A file that is not a readable JSON object is an error.
pub fn read(home: String, file: String) -> Result(Dynamic, String) {
  settings_store.load(home, file) |> result.map(dynamic_object)
}

/// The object under `key` in a document, or an empty one when it is absent.
/// A value there that is not an object is an error.
pub fn object(
  document: Dynamic,
  key: String,
) -> Result(Dict(String, Dynamic), String) {
  case decode.run(document, decode.at([key], decode.dynamic)) {
    Error(_) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("invalid settings section")
  }
}

/// Runs `run` while holding the settings lock of `home`. A nested call in the
/// same process keeps the outer lock.
pub fn with_lock(
  home: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  settings_store.with_lock(home, run)
}

/// Replaces each named document with its JSON value, all together.
pub fn commit_group(
  home: String,
  documents: Dict(String, Dynamic),
) -> Result(Nil, String) {
  settings_store.commit(home, documents)
  |> result.map_error(fn(error) {
    case error {
      settings_store.Unavailable(reason) -> reason
      settings_store.Refused -> "invalid settings"
    }
  })
}

/// The `mcp` section of `creds.json`: each server's saved secrets. An absent
/// file has none.
pub fn mcp_secrets(home: String) -> Result(Dict(String, Dynamic), Dynamic) {
  native_mcp(home)
}

@external(erlang, "gleam_stdlib", "identity")
fn dynamic_object(document: Dict(String, Dynamic)) -> Dynamic

@external(erlang, "albedo_credentials", "mcp")
fn native_mcp(home: String) -> Result(Dict(String, Dynamic), Dynamic)
