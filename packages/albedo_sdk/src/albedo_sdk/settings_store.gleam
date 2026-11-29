//// The per-home settings store: its lock, durable group publication, crash
//// recovery and bounded document reads. Every persisted settings and
//// credential mutation holds the home's lock. A lock holder recovers a
//// committed group before it reads or writes settings.
////
//// Publication is one durable recovery record, `.settings-recovery`, written
//// and replayed by `albedo_file/journal`. It holds the replacement bytes, so
//// recovery does not depend on a temporary file surviving a rename or
//// process failure. Once the record and its name are durable, recovery
//// completes the replacement rather than undoing it. This module decides
//// which documents a group may replace, their limits, and the messages.
////
//// `load`, `section`, `commit` and `lock` report failures as values. The
//// older `read`, `object`, `commit_group` and `check` raise a settings
//// failure instead, the term `{settings, Message}` thrown with Erlang's
//// `throw`. Call those only inside `guarded`, which turns a raised settings
//// failure into its message and any other crash, including a Gleam `panic`
//// or failed `let assert`, into `"invalid settings"`.

import albedo_file/info as file_info
import albedo_file/journal
import albedo_json
import albedo_process/lock as key_lock
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/json
import gleam/list
import gleam/result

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
        key_lock.hold(key, key_lock.Within(wait_ms), fn() {
          use <- holding(key)
          recover(directory) |> result.map(fn(_) { run() })
        })
      case answer {
        Ok(Ok(value)) -> value
        Ok(Error(reason)) -> unavailable(Unrecovered(reason))
        Error(Nil) -> unavailable(Busy)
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

/// The home's group publication journal, `.settings-recovery`. Its record is
/// the term `{settings_group, 1, Documents}`, which a record written before
/// the journal moved into `albedo_file` still is.
fn journal(home: String) -> journal.Journal(StoreError) {
  journal.Journal(
    directory: home,
    record: ".settings-recovery",
    tag: "settings_group",
    limit: record_bytes,
    check: validate,
  )
}

/// Finish a committed group left by an interrupted publication, then remove
/// its record. A home without a record has nothing to do. Errors name the
/// failed step only.
pub fn recover(home: String) -> Result(Nil, String) {
  journal.recover(journal(home)) |> result.map_error(recovery_reason)
}

/// A recovery failure's message. It never holds the record's bytes, which
/// can include credentials.
fn recovery_reason(failure: journal.RecoveryError(StoreError)) -> String {
  case failure {
    journal.UnsafeRecord ->
      "Albedo cannot safely read the settings recovery record."
    journal.InvalidRecord | journal.RefusedRecord(Refused) ->
      "Albedo cannot recover settings because the recovery record is invalid."
    journal.RefusedRecord(Unavailable(reason)) ->
      "settings recovery could not complete: " <> reason
    journal.RecoveryFailed(step, reason) ->
      "settings recovery could not complete: " <> failed(step, reason)
  }
}

/// A step's failure, naming its POSIX reason.
fn failed(step: journal.Step, reason: Atom) -> String {
  let step = case step {
    journal.WriteRecord -> "write the recovery record"
    journal.ReadRecord -> "read the recovery record"
    journal.WriteFile(file) -> "write " <> file
    journal.DeleteRecord -> "delete the recovery record"
    journal.OpenDirectory -> "open the settings directory"
    journal.SyncDirectory -> "sync the settings directory"
  }
  step <> " failed (" <> atom.to_string(reason) <> ")"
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
  journal.commit(journal(home), documents)
  |> result.map_error(fn(failure) {
    case failure {
      journal.Refused(refusal) -> refusal
      journal.Unrecovered(failure) -> Unavailable(recovery_reason(failure))
      journal.Failed(journal.WriteRecord, _) ->
        Unavailable("could not publish settings")
      journal.Failed(step, reason) -> Unavailable(failed(step, reason))
    }
  })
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

// ---- reads ------------------------------------------------------------------

/// Settings files whose reads hold the settings lock of their directory.
const locked_files = [
  "config.json",
  "creds.json",
  "extensions.json",
  "capabilities.json",
  "picker.json",
]

/// The JSON value in a file. Reads of settings files hold the settings lock
/// of their directory and report `busy` when it stays held. Other errors are
/// the native reasons: `enoent` and other POSIX atoms, and `invalid` for
/// content that is not JSON.
pub fn read_json(path: String) -> Result(Dynamic, Atom) {
  let path = characters_to_binary(path)
  case list.contains(locked_files, basename(path)) {
    True ->
      lock(dirname(path), fn() { read_json_unlocked(path) }, fn(_) {
        Error(atom.create("busy"))
      })
    False -> read_json_unlocked(path)
  }
}

fn read_json_unlocked(path: String) -> Result(Dynamic, Atom) {
  case read_file(path) {
    Ok(bytes) ->
      json.parse_bits(bytes, decode.dynamic)
      |> result.replace_error(atom.create("invalid"))
    Error(reason) -> Error(reason)
  }
}

/// The JSON object in a file, read as `read_json` reads it. Another JSON
/// value is `invalid`.
pub fn read_object(path: String) -> Result(Dict(String, Dynamic), Atom) {
  use value <- result.try(read_json(path))
  as_object(value) |> result.replace_error(atom.create("invalid"))
}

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
        Error(file_info.Missing) -> Ok(dict.new())
        Error(file_info.Unreadable(_)) ->
          Error(file <> " is not a readable settings file")
        Ok(info) ->
          case info.kind == file_info.Regular && info.size <= document_bytes {
            False -> Error(file <> " is not a readable settings file")
            True ->
              read_object(path)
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
    Error(file_info.Missing) -> Ok(<<"{}">>)
    Error(file_info.Unreadable(_)) -> unreadable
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
  bit_array.from_string(albedo_json.encode(value))
}

// ---- raising API ------------------------------------------------------------

/// A raised settings failure, the term `{settings, Message}` thrown with
/// Erlang's `throw`. `guarded` catches it.
type Raised {
  Settings(message: String)
}

/// Why a raising commit refused its documents, the error
/// `invalid_settings_replacement`. `guarded` answers it as
/// `"invalid settings"`, like any other crash.
type Refusal {
  InvalidSettingsReplacement
}

/// Run `run`, turning a raised settings failure into its message and any other
/// crash into `"invalid settings"`.
pub fn guarded(run: fn() -> Result(a, String)) -> Result(a, String) {
  case albedo_protect.rescue(run) {
    Ok(result) -> result
    Error(crash) -> Error(raised(crash) |> result.unwrap("invalid settings"))
  }
}

/// The message of a raised settings failure.
fn raised(crash: albedo_protect.Crash) -> Result(String, Nil) {
  use <- bool.guard(crash.class != atom.create("throw"), Error(Nil))
  let settings = {
    use tag <- decode.field(0, atom.decoder())
    use message <- decode.field(1, decode.string)
    case tag == atom.create("settings") {
      True -> decode.success(message)
      False -> decode.failure("", "settings failure")
    }
  }
  decode.run(crash.reason, settings) |> result.replace_error(Nil)
}

/// The value of `result`, raising its error as a settings failure.
fn value(result: Result(a, String)) -> a {
  case result {
    Ok(value) -> value
    Error(message) -> throw(Settings(message))
  }
}

/// `load`, raising its failure. Call it only inside `guarded`.
pub fn read(home: String, file: String) -> Dict(String, Dynamic) {
  value(load(home, file))
}

/// `read` without decoding the document's type.
pub fn read_dynamic(home: String, file: String) -> Dynamic {
  to_dynamic(read(home, file))
}

/// `section`, raising its failure. Call it only inside `guarded`.
pub fn object(
  key: String,
  document: Dict(String, Dynamic),
) -> Dict(String, Dynamic) {
  value(section(document, key))
}

/// `commit`, raising its failure. Call it only inside `guarded`.
pub fn commit_group(home: String, documents: Dict(String, Dynamic)) -> Nil {
  case commit(home, documents) {
    Ok(Nil) -> Nil
    Error(Unavailable(reason)) -> throw(Settings(reason))
    Error(Refused) -> erlang_error(InvalidSettingsReplacement)
  }
}

/// Raise the error of a failed result as a settings failure.
pub fn check(result: Result(a, String)) -> Nil {
  let _ = value(result)
  Nil
}

/// The JSON `null` value as the native JSON codec reads and writes it.
pub fn null() -> Dynamic {
  atom.create("null") |> atom.to_dynamic
}

/// Any Gleam value as dynamic data, for documents passed to the store. Gleam
/// dicts, strings, ints, floats, bools and lists are their JSON terms.
@external(erlang, "gleam_stdlib", "identity")
pub fn to_dynamic(value: a) -> Dynamic

// ---- natives ----------------------------------------------------------------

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

@external(erlang, "erlang", "throw")
fn throw(raised: Raised) -> a

@external(erlang, "erlang", "error")
fn erlang_error(refusal: Refusal) -> a

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_object(value: Dynamic) -> Dict(String, Dynamic)

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(path: String) -> String

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> Atom

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "basename")
fn basename(path: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Atom)

type Device

@external(erlang, "file", "open")
fn open(path: String, modes: List(Atom)) -> Result(Device, Dynamic)

@external(erlang, "file", "read")
fn read_device(device: Device, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic
