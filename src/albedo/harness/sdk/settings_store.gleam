//// Typed bindings to the per-home settings lock and the core settings store
//// (`albedo_settings_store`, `albedo_settings_lock`). The store owns
//// recovery, publication and the file formats. SDK owners use these
//// bindings to read and commit settings documents under the shared lock.
////
//// `read`, `object`, `commit_group` and `check` raise a settings failure
//// instead of returning one. Call them only inside `guarded`, which turns a
//// raised settings failure into its message and any other crash, including a
//// Gleam `panic` or failed `let assert`, into `"invalid settings"`.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom

/// Run `run` under the home's settings lock. Nested calls in the same process
/// reuse the held lock. A lock that stays busy returns
/// `Error("settings store is busy")`.
@external(erlang, "albedo_settings_store", "with_lock")
pub fn with_lock(
  home: String,
  run: fn() -> Result(a, String),
) -> Result(a, String)

/// Run `run` under the home's settings lock, or `busy` when the lock stays
/// held past its wait. Nested calls in the same process reuse the held lock.
@external(erlang, "albedo_settings_lock", "with_lock")
pub fn lock(home: String, run: fn() -> a, busy: fn() -> a) -> a

/// Run `run`, turning a raised settings failure into its message and any other
/// crash into `"invalid settings"`.
@external(erlang, "albedo_settings_store", "guarded")
pub fn guarded(run: fn() -> Result(a, String)) -> Result(a, String)

/// One settings document as a JSON object. A missing file reads as empty.
/// Raises when the file is unreadable, too large, or not a JSON object.
@external(erlang, "albedo_settings_store", "read")
pub fn read(home: String, file: String) -> Dict(String, Dynamic)

/// `read` without decoding the document's type.
@external(erlang, "albedo_settings_store", "read")
pub fn read_dynamic(home: String, file: String) -> Dynamic

/// The object under `key`, empty when absent. Raises when it is not an object.
@external(erlang, "albedo_settings_store", "object")
pub fn object(
  key: String,
  document: Dict(String, Dynamic),
) -> Dict(String, Dynamic)

/// Durably replace up to six settings documents as one group. Each value is
/// encoded as JSON. Raises when the group cannot be published.
@external(erlang, "albedo_settings_store", "commit_group")
pub fn commit_group(home: String, documents: Dict(String, Dynamic)) -> Dynamic

/// Raise the error of a failed result as a settings failure.
@external(erlang, "albedo_settings_store", "check")
pub fn check(result: Result(a, String)) -> Dynamic

/// The JSON `null` value as the native JSON codec reads and writes it.
pub fn null() -> Dynamic {
  atom.create("null") |> atom.to_dynamic
}

/// Any Gleam value as dynamic data, for documents passed to the store. Gleam
/// dicts, strings, ints, floats, bools and lists are their JSON terms.
@external(erlang, "gleam_stdlib", "identity")
pub fn to_dynamic(value: a) -> Dynamic
