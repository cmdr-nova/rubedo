//// The per-home settings store: its lock, durable group publication, crash
//// recovery and bounded document reads. Every persisted settings and
//// credential mutation holds the home's lock. A lock holder recovers a
//// committed group before it reads or writes settings.
////
//// Publication is one durable recovery record, `.settings-recovery`. It holds
//// the replacement bytes, so recovery does not depend on a temporary file
//// surviving a rename or process failure. Once the record and its name are
//// durable, recovery completes the replacement rather than undoing it.
////
//// `load`, `section`, `commit` and `lock` report failures as values. The
//// older `read`, `object`, `commit_group` and `check` raise a settings
//// failure instead. Call those only inside `guarded`, which turns a raised
//// settings failure into its message and any other crash, including a Gleam
//// `panic` or failed `let assert`, into `"invalid settings"`.

import albedo/harness/file_info
import albedo_protect
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// The largest `capabilities.json` the store reads or publishes.
pub const capability_bytes = 1_048_576

/// The largest other settings document the store reads or publishes.
const document_bytes = 2_097_152

/// The largest recovery record recovery reads.
const record_bytes = 12_582_912

/// How long a caller waits for the lock before it reports the store busy.
const wait_ms = 20_000

/// The documents a group commit may replace.
const publishable = [
  "config.json",
  "creds.json",
  "extensions.json",
  "capabilities.json",
  "picker.json",
  "models.json",
  "oauth-logins.json",
  "settings-revisions.json",
]

/// Why the home's lock could not be taken.
pub type LockFailure {
  /// Another holder kept the lock past the wait.
  Busy
  /// A committed group could not be recovered. The reason names the failed
  /// step and never holds the record's bytes, which can include credentials.
  Unrecovered(String)
}

/// Why a store operation failed.
pub type StoreError {
  /// The documents could not be read, recovered or published. The reason
  /// names the file or step and holds no settings content.
  Unavailable(String)
  /// A replacement document was refused before anything was written: a file
  /// the store does not publish, one over its byte limit, or one that is not
  /// a JSON object.
  Refused
}

/// The message for a lock that could not be taken: `busy` when it stayed
/// held, the recovery reason otherwise.
pub fn reason(failure: LockFailure, busy busy: String) -> String {
  case failure {
    Busy -> busy
    Unrecovered(reason) -> reason
  }
}

// ---- lock -------------------------------------------------------------------

/// Run `run` under the home's settings lock, after recovering any committed
/// group. Nested calls in the same process reuse the held lock and do not
/// recover again. `unavailable` answers when the lock stays held past its
/// wait or recovery fails.
///
/// One daemon owns each home. This lock serializes its settings mutations,
/// including credential updates. It is not shared with CLI processes.
pub fn lock(
  home: String,
  run: fn() -> a,
  unavailable: fn(LockFailure) -> a,
) -> a {
  let directory = directory(home)
  let key = AlbedoSettingsLock(directory)
  case is_held(key) {
    True -> run()
    False -> {
      let answer =
        trans(
          key,
          fn() {
            use <- holding(key)
            case recover(directory) {
              Ok(Nil) -> Ok(run())
              Error(reason) -> Error(reason)
            }
          },
          wait_ms,
        )
      case answer == atom.to_dynamic(atom.create("busy")) {
        True -> unavailable(Busy)
        False ->
          case element(2, answer) {
            Ok(value) -> value
            Error(reason) -> unavailable(Unrecovered(reason))
          }
      }
    }
  }
}

/// Run `run` under the home's settings lock. A lock that stays busy is
/// `Error("settings store is busy")`, and a failed recovery is its reason.
pub fn with_lock(
  home: String,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  lock(home, run, fn(failure) {
    Error(reason(failure, busy: "settings store is busy"))
  })
}

/// The lock's key, `{albedo_settings_lock, Directory}` as Erlang sees it.
type LockKey {
  AlbedoSettingsLock(directory: String)
}

fn is_held(key: LockKey) -> Bool {
  get(key) == atom.to_dynamic(atom.create("held"))
}

/// The home as given when it is already absolute, which the daemon's is.
/// `filename:absname/1` asks the OS for the working directory even then, and
/// that call fails when the process is out of file descriptors, which would
/// crash a settings read that otherwise reports its error.
fn directory(home: String) -> String {
  let home = characters_to_binary(home)
  case pathtype(home) == atom.create("absolute") {
    True -> home
    False -> characters_to_binary(absname(home))
  }
}

// ---- recovery ---------------------------------------------------------------

/// Finish a committed group left by an interrupted publication, then remove
/// its record. A home without a record has nothing to do. Errors name the
/// failed step only.
pub fn recover(home: String) -> Result(Nil, String) {
  let journal = join(home, ".settings-recovery")
  case file_info.read_link(journal) {
    Error(reason) ->
      case file_info.is(reason, "enoent") {
        True -> Ok(Nil)
        False -> Error("settings recovery record is unsafe or unreadable")
      }
    Ok(info) ->
      case
        info.kind == file_info.Regular
        && info.size <= record_bytes
        && int.bitwise_and(info.mode, 0o077) == 0
      {
        False -> Error("settings recovery record is unsafe or unreadable")
        True ->
          replay(home, journal)
          |> result.map_error(fn(failure) {
            "settings recovery could not complete: "
            <> case failure {
              Unavailable(step) -> step
              Refused -> "the record is invalid"
            }
          })
      }
  }
}

fn replay(home: String, journal: String) -> Result(Nil, StoreError) {
  use bytes <- result.try(
    read_file(journal)
    |> result.map_error(fn(reason) {
      Unavailable(failed("read the recovery record", atom.to_dynamic(reason)))
    }),
  )
  use documents <- result.try(record(bytes))
  use _ <- result.try(validate(documents))
  use _ <- result.try(publish(home, documents))
  use _ <- result.try(
    posix("delete the recovery record", delete(journal))
    |> result.map_error(Unavailable),
  )
  sync_directory(home)
}

/// The record's documents. A record that is not the term `commit` writes is
/// refused.
fn record(bytes: BitArray) -> Result(Dict(String, BitArray), StoreError) {
  use term <- result.try(
    albedo_protect.attempt(fn() { binary_to_term(bytes, [Safe]) })
    |> result.replace_error(Refused),
  )
  let decoder = {
    use tag <- decode.field(0, atom.decoder())
    use version <- decode.field(1, decode.int)
    use documents <- decode.field(
      2,
      decode.dict(decode.string, decode.bit_array),
    )
    case tag == atom.create("settings_group") && version == 1 {
      True -> decode.success(documents)
      False -> decode.failure(documents, "settings group record")
    }
  }
  decode.run(term, decoder) |> result.replace_error(Refused)
}

/// Replace each destination in name order, then sync the directory.
fn publish(
  home: String,
  documents: Dict(String, BitArray),
) -> Result(Nil, StoreError) {
  use _ <- result.try(
    dict.to_list(documents)
    |> list.sort(fn(first, second) { string.compare(first.0, second.0) })
    |> list.try_each(fn(document) {
      let #(file, bytes) = document
      case write_private(join(home, file), bit_array_dynamic(bytes)) {
        Ok(Nil) -> Ok(Nil)
        Error(reason) -> Error(Unavailable(failed("write " <> file, reason)))
      }
    }),
  )
  sync_directory(home)
}

// ---- publication ------------------------------------------------------------

/// Durably replace up to six settings documents as one group. Each value is
/// encoded as JSON. The caller holds the home's lock across the read this
/// group depends on and the commit.
///
/// Destination replacement waits until the recovery record and its name are
/// durable. Before then the destinations are unchanged. After it, a failure
/// is completed by the next lock holder's recovery.
pub fn commit(
  home: String,
  documents: Dict(String, Dynamic),
) -> Result(Nil, StoreError) {
  let documents = dict.map_values(documents, fn(_, value) { encode(value) })
  use _ <- result.try(validate(documents))
  let journal = join(home, ".settings-recovery")
  use _ <- result.try(recover(home) |> result.map_error(Unavailable))
  use _ <- result.try(
    write_private(journal, term_to_binary(SettingsGroup(1, documents)))
    |> result.replace_error(Unavailable("could not publish settings")),
  )
  use _ <- result.try(sync_directory(home))
  recover(home) |> result.map_error(Unavailable)
}

/// The record term, `{settings_group, 1, Documents}` as Erlang sees it.
type Record {
  SettingsGroup(version: Int, documents: Dict(String, BitArray))
}

fn validate(documents: Dict(String, BitArray)) -> Result(Nil, StoreError) {
  let count = dict.size(documents)
  case count > 0 && count <= 6 {
    False -> Error(Unavailable("invalid settings replacement"))
    True ->
      dict.to_list(documents)
      |> list.try_each(fn(document) {
        let #(file, bytes) = document
        let limit = case file {
          "capabilities.json" -> capability_bytes
          _ -> document_bytes
        }
        case
          list.contains(publishable, file)
          && bit_array.byte_size(bytes) <= limit
          && is_object(bytes)
        {
          True -> Ok(Nil)
          False -> Error(Refused)
        }
      })
  }
}

fn is_object(bytes: BitArray) -> Bool {
  case json.parse_bits(bytes, decode.dynamic) {
    Ok(value) -> is_map(value)
    Error(_) -> False
  }
}

fn sync_directory(home: String) -> Result(Nil, StoreError) {
  use device <- result.try(
    open(home, [
      atom.create("read"),
      atom.create("raw"),
      atom.create("directory"),
    ])
    |> result.map_error(fn(reason) {
      Unavailable(failed("open the settings directory", reason))
    }),
  )
  let synced = posix("sync the settings directory", sync(device))
  let _ = close(device)
  synced |> result.map_error(Unavailable)
}

/// `ok` as `Ok(Nil)`, and `{error, Reason}` as the step's failure.
fn posix(step: String, outcome: Dynamic) -> Result(Nil, String) {
  case outcome == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False ->
      Error(failed(
        step,
        decode.run(outcome, decode.at([1], decode.dynamic))
          |> result.unwrap(outcome),
      ))
  }
}

/// A step's failure, naming a POSIX reason when there is one.
fn failed(step: String, reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(reason) -> step <> " failed (" <> atom.to_string(reason) <> ")"
    Error(_) -> step <> " failed"
  }
}

// ---- reads ------------------------------------------------------------------

/// One settings document as a JSON object. A missing file reads as empty.
/// Reads of `config.json`, `creds.json`, `extensions.json`,
/// `capabilities.json` and `picker.json` hold the home's lock.
pub fn load(
  home: String,
  file: String,
) -> Result(Dict(String, Dynamic), String) {
  case file {
    "capabilities.json" -> {
      let unreadable = "capabilities.json is not a readable JSON object"
      use bytes <- result.try(read_capabilities(home))
      case json.parse_bits(bytes, decode.dynamic) {
        Ok(value) -> as_object(value) |> result.replace_error(unreadable)
        Error(_) -> Error(unreadable)
      }
    }
    _ -> {
      let path = join(home, file)
      case file_info.read(path) {
        Error(reason) ->
          case file_info.is(reason, "enoent") {
            True -> Ok(dict.new())
            False -> Error(file <> " is not a readable settings file")
          }
        Ok(info) ->
          case info.kind == file_info.Regular && info.size <= document_bytes {
            False -> Error(file <> " is not a readable settings file")
            True ->
              credential_read(path)
              |> result.replace_error(file <> " is not a readable JSON object")
          }
      }
    }
  }
}

/// The bytes of `capabilities.json` under the home's lock, `{}` when it is
/// missing. A file over `capability_bytes` is an error.
pub fn read_capabilities(home: String) -> Result(BitArray, String) {
  lock(home, fn() { read_capabilities_locked(home) }, fn(failure) {
    Error(reason(failure, busy: "settings store is busy"))
  })
}

fn read_capabilities_locked(home: String) -> Result(BitArray, String) {
  let unreadable = Error("could not read capabilities.json")
  let path = join(home, "capabilities.json")
  case file_info.read(path) {
    Error(reason) ->
      case file_info.is(reason, "enoent") {
        True -> Ok(<<"{}">>)
        False -> unreadable
      }
    Ok(info) if info.kind == file_info.Regular ->
      case
        open(path, [
          atom.create("read"),
          atom.create("binary"),
          atom.create("raw"),
        ])
      {
        Error(_) -> unreadable
        Ok(device) -> {
          let read = read_device(device, capability_bytes + 1)
          let _ = close(device)
          case read == atom.to_dynamic(atom.create("eof")) {
            True -> Ok(<<>>)
            False ->
              case decode.run(read, decode.at([1], decode.bit_array)) {
                Ok(bytes) ->
                  case bit_array.byte_size(bytes) <= capability_bytes {
                    True -> Ok(bytes)
                    False -> unreadable
                  }
                Error(_) -> unreadable
              }
          }
        }
      }
    Ok(_) -> unreadable
  }
}

/// The object under `key`, empty when absent, and an error when the value
/// there is not an object.
pub fn section(
  document: Dict(String, Dynamic),
  key: String,
) -> Result(Dict(String, Dynamic), String) {
  case dict.get(document, key) {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      as_object(value) |> result.replace_error("invalid settings section")
  }
}

/// `value` as an object without copying it, or an error for any other JSON
/// value.
fn as_object(value: Dynamic) -> Result(Dict(String, Dynamic), Nil) {
  case is_map(value) {
    True -> Ok(unsafe_object(value))
    False -> Error(Nil)
  }
}

/// A value as compact JSON, encoded as the native JSON codec does.
pub fn encode(value: Dynamic) -> BitArray {
  iolist_to_binary(json_encode(value))
}

// ---- raising API ------------------------------------------------------------

/// Run `run`, turning a raised settings failure into its message and any other
/// crash into `"invalid settings"`.
@external(erlang, "albedo_settings_store", "guarded")
pub fn guarded(run: fn() -> Result(a, String)) -> Result(a, String)

/// `load`, raising its failure. Call it only inside `guarded`.
@external(erlang, "albedo_settings_store", "read")
pub fn read(home: String, file: String) -> Dict(String, Dynamic)

/// `read` without decoding the document's type.
@external(erlang, "albedo_settings_store", "read")
pub fn read_dynamic(home: String, file: String) -> Dynamic

/// `section`, raising its failure. Call it only inside `guarded`.
@external(erlang, "albedo_settings_store", "object")
pub fn object(
  key: String,
  document: Dict(String, Dynamic),
) -> Dict(String, Dynamic)

/// `commit`, raising its failure. Call it only inside `guarded`.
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

// ---- natives ----------------------------------------------------------------

type TermOption {
  Safe
}

/// `harness/lock.trans` answers `{ok, Value}` or `busy`.
@external(erlang, "albedo@harness@lock", "trans")
fn trans(key: LockKey, run: fn() -> a, timeout: Int) -> Dynamic

/// Marks `key` held in this process while `run` runs, clearing it however
/// `run` ends. A run that crashes inside a process that survives, because a
/// caller caught the crash, must still clear its mark, or later calls in that
/// process would skip the lock.
fn holding(key: LockKey, run: fn() -> a) -> a {
  put(key, atom.create("held"))
  albedo_protect.finally(run, fn() { erase(key) })
}

@external(erlang, "erlang", "put")
fn put(key: LockKey, value: Atom) -> Dynamic

@external(erlang, "erlang", "erase")
fn erase(key: LockKey) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: LockKey) -> Dynamic

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> a

// credential_store takes this module's lock, so its reads and private
// writes are reached by compiled name rather than imported.
@external(erlang, "albedo@harness@sdk@credential_store", "read")
fn credential_read(path: String) -> Result(Dict(String, Dynamic), Atom)

@external(erlang, "albedo@harness@sdk@credential_store", "write")
fn write_private(path: String, data: Dynamic) -> Result(Nil, Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn bit_array_dynamic(bytes: BitArray) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_object(value: Dynamic) -> Dict(String, Dynamic)

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: Record) -> Dynamic

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(TermOption)) -> Dynamic

@external(erlang, "json", "encode")
fn json_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(iodata: Dynamic) -> BitArray

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(path: String) -> String

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> Atom

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Atom)

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

type Device

@external(erlang, "file", "open")
fn open(path: String, modes: List(Atom)) -> Result(Device, Dynamic)

@external(erlang, "file", "read")
fn read_device(device: Device, size: Int) -> Dynamic

@external(erlang, "file", "sync")
fn sync(device: Device) -> Dynamic

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic
