//// creds.json, the one file holding every secret albedo keeps, and the
//// storage helpers around it: private atomic writes and the credential
//// sections. Mutations use the shared per-home settings lock.
////
//// Sections: `accounts` holds OAuth accounts and keys by provider store key,
//// one object or a list. `providers` holds a profile's apiKey by profile
//// name. `mcp` holds an MCP server's bearerToken, headers and env by server
//// name.
////
//// Read errors are the native reasons: `enoent` and other POSIX atoms,
//// `invalid` for content that is not the expected JSON, and `busy` when the
//// settings lock stays held.

import albedo/harness/sdk/settings_store
import albedo_clock
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A JSON object as the native codec reads and writes it.
pub type Object =
  Dict(String, Dynamic)

/// `$home/creds.json`.
pub fn path(home: String) -> String {
  join(home, "creds.json")
}

/// The directory holding `$home/creds.json`, which names the settings lock
/// that guards it.
pub fn directory(home: String) -> String {
  dirname(path(home))
}

fn config_path(home: String) -> String {
  join(home, "config.json")
}

// ---- files ------------------------------------------------------------------

/// Settings files whose reads hold the settings lock of their directory.
const locked_files = [
  "config.json",
  "creds.json",
  "extensions.json",
  "capabilities.json",
  "picker.json",
]

/// The JSON value in a file. Reads of settings files hold the settings lock
/// of their directory and report `busy` when it stays held.
pub fn read_json(path: String) -> Result(Dynamic, Atom) {
  let path = text_path(path)
  case list.contains(locked_files, basename(path)) {
    True ->
      settings_store.lock(dirname(path), fn() { read_json_locked(path) }, fn(_) {
        Error(atom.create("busy"))
      })
    False -> read_json_locked(path)
  }
}

fn read_json_locked(path: String) -> Result(Dynamic, Atom) {
  case read_file(path) {
    Ok(bytes) ->
      json.parse_bits(bytes, decode.dynamic)
      |> result.replace_error(atom.create("invalid"))
    Error(reason) -> Error(reason)
  }
}

/// The JSON value in a file, or `default` when it cannot be read.
pub fn read_json_or(path: String, default: Dynamic) -> Dynamic {
  read_json(path) |> result.unwrap(default)
}

/// The JSON object in a file. Another JSON value is `invalid`.
pub fn read(path: String) -> Result(Object, Atom) {
  use value <- result.try(read_json(path))
  object(value) |> result.replace_error(atom.create("invalid"))
}

/// Replace a file with `data`, readable only by its owner, synced before it
/// is renamed into place. `data` is written as is when it is a binary or an
/// iolist, and encoded as JSON otherwise.
pub fn write(path: String, data: Dynamic) -> Result(Nil, Dynamic) {
  write_with(path, data, True, Some(0o600))
}

/// Replace a file through an exclusive temporary file in its directory,
/// creating the directory when needed. `mode` is set before any byte is
/// written. `sync` flushes the file before the rename. The temporary file is
/// removed whatever the outcome.
pub fn write_with(
  path: String,
  data: Dynamic,
  sync: Bool,
  mode: Option(Int),
) -> Result(Nil, Dynamic) {
  let path = text_path(path)
  let temporary =
    path <> ".tmp." <> int.to_string(unique_integer([atom.create("positive")]))
  let _ = ensure_dir(path)
  let bytes = case decode.run(data, decode.bit_array) {
    Ok(bytes) -> bytes
    Error(_) ->
      case is_list(data) {
        True -> iolist_to_binary(data)
        False -> iolist_to_binary(json_encode(data))
      }
  }
  case
    open(temporary, [
      atom.create("write"),
      atom.create("binary"),
      atom.create("exclusive"),
    ])
  {
    Error(reason) -> Error(reason)
    Ok(device) -> {
      let written = {
        use _ <- result.try(case mode {
          Some(mode) -> posix(change_mode(temporary, mode))
          None -> Ok(Nil)
        })
        use _ <- result.try(posix(write_file(device, bytes)))
        use _ <- result.try(case sync {
          True -> posix(sync_file(device))
          False -> Ok(Nil)
        })
        posix(rename(temporary, path))
      }
      let _ = close(device)
      let _ = delete(temporary)
      written
    }
  }
}

/// `ok` as `Ok(Nil)`, `{error, Reason}` as `Error(Reason)`.
fn posix(outcome: Dynamic) -> Result(Nil, Dynamic) {
  case outcome == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False ->
      decode.run(outcome, decode.at([1], decode.dynamic))
      |> result.unwrap(outcome)
      |> Error
  }
}

/// Whether a regular file is missing or older than `max_age_ms`.
pub fn stale(path: String, max_age_ms: Int) -> Bool {
  let modified = {
    use info <- result.try(
      read_file_info(text_path(path), [
        #(atom.create("time"), atom.create("posix")),
      ])
      |> result.replace_error(Nil),
    )
    decode.run(info, {
      use kind <- decode.subfield([2], atom.decoder())
      use modified <- decode.subfield([5], decode.int)
      decode.success(#(kind, modified))
    })
    |> result.replace_error(Nil)
  }
  case modified {
    Ok(#(kind, modified)) ->
      case kind == atom.create("regular") {
        True -> !{ albedo_clock.system_ms() - modified * 1000 < max_age_ms }
        False -> True
      }
    Error(_) -> True
  }
}

// ---- sections ---------------------------------------------------------------

/// The saved accounts by store key. A creds.json not yet written is
/// `enoent`.
pub fn accounts(path: String) -> Result(Object, Atom) {
  section(path, "accounts")
}

/// Replace the saved accounts. The caller holds the settings lock.
pub fn put_accounts(path: String, accounts: Object) -> Result(Nil, Dynamic) {
  put_section(path, "accounts", accounts)
}

fn section(path: String, name: String) -> Result(Object, Atom) {
  use document <- result.try(read(path))
  case dict.get(document, name) {
    Error(_) -> Ok(dict.new())
    Ok(found) -> object(found) |> result.replace_error(atom.create("invalid"))
  }
}

/// Rewrites one section, keeping the others as they stand. An empty section
/// is dropped. An unreadable file is left alone rather than replaced.
fn put_section(
  path: String,
  name: String,
  section: Object,
) -> Result(Nil, Dynamic) {
  let current = case read(path) {
    Ok(document) -> Ok(document)
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Ok(dict.new())
        False -> Error(Nil)
      }
  }
  case current {
    Ok(found) ->
      case dict.is_empty(section) {
        True -> write(path, to_dynamic(dict.delete(found, name)))
        False ->
          write(path, to_dynamic(dict.insert(found, name, to_dynamic(section))))
      }
    Error(_) -> Error(atom.to_dynamic(atom.create("invalid")))
  }
}

/// Every profile's saved apiKey, by profile name.
fn provider_keys(home: String) -> Dict(String, String) {
  case section(path(home), "providers") {
    Ok(profiles) -> keys(profiles)
    Error(_) -> dict.new()
  }
}

/// The nonempty apiKey of every profile that has one.
fn keys(profiles: Object) -> Dict(String, String) {
  dict.to_list(profiles)
  |> list.filter_map(fn(entry) {
    use profile <- result.try(object(entry.1))
    case text(profile, "apiKey") {
      Ok(key) if key != "" -> Ok(#(entry.0, key))
      _ -> Error(Nil)
    }
  })
  |> dict.from_list
}

/// Every MCP server's secrets, by server name. A missing creds.json has
/// none.
pub fn mcp(home: String) -> Result(Object, Atom) {
  case section(path(home), "mcp") {
    Ok(servers) -> Ok(dict.filter(servers, fn(_, secret) { is_object(secret) }))
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Ok(dict.new())
        False -> Error(reason)
      }
  }
}

/// config.json with each profile's saved apiKey filled in, read under the
/// settings lock. A key still written in config.json is a hand edit newer
/// than the saved one, so it wins until the next boot moves it.
pub fn config(home: String) -> Result(Object, Atom) {
  settings_store.lock(home, fn() { config_locked(home) }, fn(_) {
    Error(atom.create("busy"))
  })
}

fn config_locked(home: String) -> Result(Object, Atom) {
  use config <- result.map(read(config_path(home)))
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) -> {
      let saved = provider_keys(home)
      let filled =
        dict.map_values(profiles, fn(name, profile) {
          with_key(profile, dict.get(saved, name) |> result.unwrap(""))
        })
      dict.insert(config, "providers", to_dynamic(filled))
    }
    Error(_) -> {
      let key = dict.get(provider_keys(home), "default") |> result.unwrap("")
      let assert Ok(flat) = object(with_key(to_dynamic(config), key))
      flat
    }
  }
}

fn with_key(profile: Dynamic, key: String) -> Dynamic {
  case object(profile) {
    Ok(fields) ->
      case text(fields, "apiKey"), key {
        Ok(saved), _ if saved != "" -> profile
        _, "" -> profile
        _, _ -> to_dynamic(dict.insert(fields, "apiKey", to_dynamic(key)))
      }
    Error(_) -> profile
  }
}

/// A named profile from the credential-filled config. A missing profile is
/// an empty object. Legacy flat configs have no named profile.
pub fn profile(home: String, name: String) -> Result(Dynamic, String) {
  case config(home) {
    Ok(config) ->
      case dict.get(config, "providers") |> result.try(object) {
        Ok(profiles) ->
          Ok(dict.get(profiles, name) |> result.unwrap(to_dynamic(dict.new())))
        Error(_) -> Ok(to_dynamic(dict.new()))
      }
    Error(_) -> Error("Provider profile is unavailable")
  }
}

/// A profile's explicit public account identity confines a transport to that
/// account. No matching credential is an error rather than a silent
/// fallback. Without a binding, the selected value wins, else the first.
pub fn bound_values(
  home: String,
  profile: String,
  values: List(Object),
) -> Result(List(Object), String) {
  case profile {
    "" -> Ok(values)
    _ ->
      settings_store.lock(
        home,
        fn() {
          case config_locked(home) {
            Error(_) -> Error("Provider profile is unavailable")
            Ok(config) -> bind(config, profile, values)
          }
        },
        fn(failure) {
          Error(settings_store.reason(failure, busy: "Credential store is busy"))
        },
      )
  }
}

fn bind(
  config: Object,
  profile: String,
  values: List(Object),
) -> Result(List(Object), String) {
  let saved = case dict.get(config, "providers") {
    Ok(profiles) -> {
      let assert Ok(profiles) = object(profiles)
      dict.get(profiles, profile) |> result.unwrap(to_dynamic(dict.new()))
    }
    Error(_) if profile == "default" -> to_dynamic(config)
    Error(_) -> to_dynamic(dict.new())
  }
  let assert Ok(saved) = object(saved)
  let null = null()
  let id_of = fn(value: Object) { field(value, "_albedo_account_id") }
  let account_id = field(saved, "accountId")
  let account_ids = field(saved, "accountIds")
  let id_list = decode.run(account_ids, decode.list(decode.dynamic))
  case account_id == null, id_list, account_ids == null {
    True, Ok([_, ..] as ids), _ -> {
      let selected =
        list.flat_map(ids, fn(id) {
          list.filter(values, fn(value) { id_of(value) == id })
        })
      let missing =
        list.filter(ids, fn(id) {
          !list.any(selected, fn(value) { id_of(value) == id })
        })
      case selected, missing {
        [], [id, ..] -> unavailable_account(id)
        _, [] -> Ok(selected)
        _, _ ->
          case
            list.all(missing, fn(id) {
              case decode.run(id, decode.string) {
                Ok("env:" <> _) -> True
                _ -> False
              }
            })
          {
            True -> Ok(selected)
            False ->
              Error("Profile's selected accounts are unavailable; run /login")
          }
      }
    }
    True, _, True ->
      case list.find(values, flag(_, "selected")), values {
        Ok(selected), _ -> Ok([selected])
        Error(_), [first, ..] -> Ok([first])
        Error(_), [] -> Ok([])
      }
    False, _, True ->
      case decode.run(account_id, decode.string) {
        Ok(id) if id != "" ->
          case list.filter(values, fn(value) { id_of(value) == account_id }) {
            [] -> unavailable_account(account_id)
            selected -> Ok(selected)
          }
        _ -> Error("Profile's selected account is invalid")
      }
    _, _, _ -> Error("Profile's selected account is invalid")
  }
}

fn unavailable_account(id: Dynamic) -> Result(a, String) {
  case decode.run(id, decode.string) {
    Ok("env:" <> variable) ->
      Error(variable <> " is not set in the daemon's environment")
    _ -> Error("Profile's selected account is unavailable; run /login")
  }
}

// ---- account lists ----------------------------------------------------------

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

/// The saved OAuth accounts under `store`.
pub fn oauth(accounts: Object, store: String) -> List(Object) {
  values(accounts, store)
  |> list.filter(fn(value) { text(value, "type") == Ok("oauth") })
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

// ---- migration --------------------------------------------------------------

/// Moves every secret still kept elsewhere into creds.json: auth.json's
/// accounts, mcp-credentials.json's servers, and each config.json profile's
/// apiKey. creds.json is written before anything is removed, and the old
/// files go to backups/ with `stamp` in their names, so an interrupted run
/// loses nothing and the next boot finishes it. Then account migration runs.
/// Returns the files it moved secrets from.
pub fn migrate(home: String, stamp: String) -> Result(List(String), String) {
  let creds = path(home)
  settings_store.lock(
    dirname(creds),
    fn() {
      let moved = case read(creds) {
        Ok(document) -> move_secrets(home, stamp, document)
        Error(reason) ->
          case reason == atom.create("enoent") {
            True -> move_secrets(home, stamp, dict.new())
            False -> Error("creds.json is unreadable; repair it first")
          }
      }
      use moved <- result.try(moved)
      use _ <- result.map(run_account_migration(home))
      moved
    },
    fn(failure) {
      Error(settings_store.reason(failure, busy: "credential store is busy"))
    },
  )
}

fn move_secrets(
  home: String,
  stamp: String,
  document: Object,
) -> Result(List(String), String) {
  let legacy =
    [#("auth.json", "accounts"), #("mcp-credentials.json", "mcp")]
    |> list.filter_map(fn(entry) {
      let file = join(home, entry.0)
      read(file) |> result.map(fn(found) { #(file, entry.1, found) })
    })
  let config = read(config_path(home)) |> result.unwrap(dict.new())
  let saved_keys = config_keys(config)
  case legacy == [] && dict.is_empty(saved_keys) {
    True -> Ok([])
    False -> {
      let sections =
        list.map(legacy, fn(entry) {
          let #(_, section, found) = entry
          #(section, legacy_section(section, found))
        })
        |> list.append([
          #(
            "providers",
            dict.map_values(saved_keys, fn(_, key) {
              to_dynamic(dict.from_list([#("apiKey", to_dynamic(key))]))
            })
              |> to_dynamic,
          ),
        ])
      let merged = list.fold(sections, document, merge_section)
      case write(path(home), to_dynamic(merged)) {
        Ok(_) ->
          Ok(retire(
            home,
            stamp,
            list.map(legacy, fn(entry) { entry.0 }),
            config,
            saved_keys,
          ))
        Error(_) -> Error("could not write creds.json")
      }
    }
  }
}

fn legacy_section(section: String, found: Object) -> Dynamic {
  case section {
    "mcp" -> dict.get(found, "servers") |> result.unwrap(to_dynamic(dict.new()))
    _ -> to_dynamic(found)
  }
}

/// What the old file held wins over creds.json: it can only be newer.
fn merge_section(document: Object, entry: #(String, Dynamic)) -> Object {
  let #(name, found) = entry
  case object(found) {
    Ok(found) ->
      case dict.is_empty(found) {
        True -> document
        False -> {
          let current =
            dict.get(document, name)
            |> result.try(object)
            |> result.unwrap(dict.new())
          dict.insert(document, name, to_dynamic(dict.merge(current, found)))
        }
      }
    Error(_) -> document
  }
}

/// Startup owns the home and holds its mutation lock while moving secrets.
fn retire(
  home: String,
  stamp: String,
  files: List(String),
  config: Object,
  saved_keys: Dict(String, String),
) -> List(String) {
  let _ = ensure_path(join(home, "backups"))
  let backup = fn(file) {
    join(join(home, "backups"), basename(file) <> "-before-creds-" <> stamp)
  }
  let moved =
    list.filter_map(files, fn(file) {
      case move(file, backup(file)) {
        True -> Ok(basename(file))
        False -> Error(Nil)
      }
    })
  let stripped =
    !dict.is_empty(saved_keys)
    && strip_keys(home, config, backup("config.json"))
  let retired = case stripped {
    True -> list.append(moved, ["config.json"])
    False -> moved
  }
  let _ = persistent_put(migrated_key(), retired)
  retired
}

/// Each client can observe this daemon's migration. Dismissal is a saved UI
/// preference and does not destroy the native observation for other clients.
pub fn migrated() -> List(String) {
  persistent_get(migrated_key(), [])
}

fn migrated_key() -> #(Atom, Atom) {
  #(atom.create("albedo_credentials"), atom.create("migrated"))
}

fn move(file: String, to: String) -> Bool {
  case rename(file, to) == atom.to_dynamic(atom.create("ok")) {
    True -> seal(to)
    False -> False
  }
}

/// Clears every mode bit on a backup: even its owner must chmod it before
/// reading, so tools and agents running as the user never read the secrets
/// by accident. Deleting it needs only the folder, so rm -f still works.
fn seal(backup: String) -> Bool {
  let _ = change_mode(backup, 0)
  True
}

fn strip_keys(home: String, config: Object, backup: String) -> Bool {
  case copy(config_path(home), backup) {
    Ok(_) ->
      seal(backup)
      && write(config_path(home), to_dynamic(without_keys(config))) == Ok(Nil)
    Error(_) -> False
  }
}

fn config_keys(config: Object) -> Dict(String, String) {
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) -> keys(profiles)
    Error(_) ->
      case text(config, "apiKey") {
        Ok(key) if key != "" -> dict.from_list([#("default", key)])
        _ -> dict.new()
      }
  }
}

fn without_keys(config: Object) -> Object {
  case dict.get(config, "providers") |> result.try(object) {
    Ok(profiles) ->
      dict.map_values(profiles, fn(_, profile) {
        case object(profile) {
          Ok(fields) -> to_dynamic(dict.delete(fields, "apiKey"))
          Error(_) -> profile
        }
      })
      |> to_dynamic
      |> dict.insert(config, "providers", _)
    Error(_) -> dict.delete(config, "apiKey")
  }
}

// ---- values -----------------------------------------------------------------

/// `value` as an object, or an error when it is any other JSON value. The
/// object is the same term, not a copy.
pub fn object(value: Dynamic) -> Result(Object, Nil) {
  case is_map(value) {
    True -> Ok(unsafe_object(value))
    False -> Error(Nil)
  }
}

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_object(value: Dynamic) -> Object

fn is_object(value: Dynamic) -> Bool {
  result.is_ok(object(value))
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

// ---- natives ----------------------------------------------------------------

/// A path given as a binary or a character list, as a binary.
@external(erlang, "unicode", "characters_to_binary")
fn text_path(path: String) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "basename")
fn basename(path: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Atom)

@external(erlang, "file", "read_file_info")
fn read_file_info(
  path: String,
  options: List(#(Atom, Atom)),
) -> Result(Dynamic, Dynamic)

type Device

@external(erlang, "file", "open")
fn open(path: String, modes: List(Atom)) -> Result(Device, Dynamic)

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write")
fn write_file(device: Device, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync_file(device: Device) -> Dynamic

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "copy")
fn copy(from: String, to: String) -> Result(Int, Dynamic)

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(iodata: Dynamic) -> BitArray

@external(erlang, "json", "encode")
fn json_encode(value: Dynamic) -> Dynamic

@external(erlang, "persistent_term", "put")
fn persistent_put(key: #(Atom, Atom), value: List(String)) -> Dynamic

@external(erlang, "persistent_term", "get")
fn persistent_get(key: #(Atom, Atom), default: List(String)) -> List(String)

// account_migration imports this module, so it is reached by its compiled
// name rather than imported.
@external(erlang, "albedo@harness@account_migration", "run")
fn run_account_migration(home: String) -> Result(Nil, String)
