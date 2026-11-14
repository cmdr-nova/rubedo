//// Raw creds.json account lists for the SDK's credential owners. The
//// `accounts` section holds OAuth accounts and keys by provider store key,
//// one object or a list.

import albedo/harness/sdk/settings_store
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result

/// A JSON object as the native codec reads and writes it.
pub type Object =
  Dict(String, Dynamic)

/// `$home/creds.json`.
pub fn path(home: String) -> String {
  join(home, "creds.json")
}

/// The objects saved under `store`, in file order. A single object reads as
/// a list of one. Entries that are not objects are skipped.
pub fn values(accounts: Object, store: String) -> List(Object) {
  case dict.get(accounts, store) {
    Error(_) -> []
    Ok(saved) ->
      case decode.run(saved, decode.list(decode.dynamic)) {
        Ok(entries) -> list.filter_map(entries, object)
        Error(_) -> object(saved) |> result.map(list.wrap) |> result.unwrap([])
      }
  }
}

/// Replace the objects saved under `store`. None removes the key, one is
/// saved as a single object, and more are saved as a list.
pub fn put_values(
  accounts: Object,
  store: String,
  values: List(Object),
) -> Object {
  case values {
    [] -> dict.delete(accounts, store)
    [one] -> dict.insert(accounts, store, to_dynamic(one))
    _ -> dict.insert(accounts, store, to_dynamic(values))
  }
}

/// `value` as an object, or an error when it is any other JSON value.
pub fn object(value: Dynamic) -> Result(Object, Nil) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(Nil)
}

/// The string field `field`, or an error when it is absent or not a string.
pub fn text(value: Object, field: String) -> Result(String, Nil) {
  dict.get(value, field)
  |> result.try(fn(found) {
    decode.run(found, decode.string) |> result.replace_error(Nil)
  })
}

/// Whether the field holds `true`.
pub fn flag(value: Object, field: String) -> Bool {
  case dict.get(value, field) {
    Ok(found) -> decode.run(found, decode.bool) == Ok(True)
    Error(_) -> False
  }
}

/// Whether the field is absent or holds JSON `null`.
pub fn missing(value: Object, field: String) -> Bool {
  case dict.get(value, field) {
    Error(_) -> True
    Ok(found) -> found == null()
  }
}

/// The field as dynamic data, `null` when absent.
pub fn field(value: Object, name: String) -> Dynamic {
  dict.get(value, name) |> result.unwrap(null())
}

/// JSON `null` as the native codec reads it.
pub fn null() -> Dynamic {
  settings_store.null()
}

/// Any value as dynamic data. Gleam dicts, strings, ints, bools and lists are
/// their JSON terms.
@external(erlang, "gleam_stdlib", "identity")
pub fn to_dynamic(value: a) -> Dynamic

/// The saved accounts by store key, read under the settings lock. A missing
/// creds.json is an error, as is one that is unreadable.
pub fn accounts(home: String) -> Result(Object, Nil) {
  read_accounts(path(home)) |> result.replace_error(Nil)
}

/// config.json with each profile's saved apiKey filled in, read under the
/// settings lock.
pub fn config(home: String) -> Result(Object, Nil) {
  read_config(home) |> result.replace_error(Nil)
}

/// The values a profile's explicit account binding selects, read under the
/// settings lock.
@external(erlang, "albedo_credentials", "bound_values")
pub fn bound_values(
  home: String,
  profile: String,
  values: List(Object),
) -> Result(List(Object), String)

@external(erlang, "albedo_credentials", "accounts")
fn read_accounts(path: String) -> Result(Object, Dynamic)

@external(erlang, "albedo_credentials", "config")
fn read_config(home: String) -> Result(Object, Dynamic)

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String
