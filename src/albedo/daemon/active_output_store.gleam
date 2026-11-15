//// Spill files for unfinished output under `<home>/active-output`: one
//// append-only `.data` file and one `.meta` lease per content id, and a
//// `usage.etf` total held under a 1 GiB disk budget.
////
//// `.meta` files and `usage.etf` are Erlang external terms. A `.meta` holds
//// the map `#{session, owner, instance, expires}`, so files written by an
//// earlier daemon stay readable. Writers serialize on a global lock per home.
////
//// Each step asserts what it needs. A failed step fails the whole call,
//// which answers the storage error, as a crash inside the lock would.

import albedo/clock
import albedo/harness/sdk/digest
import albedo/harness/sdk/http_api
import albedo/harness/sdk/protect
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const disk = 1_073_741_824

const lease_ms = 900_000

const read_limit = 262_144

const meta_limit = 4096

const unavailable = "active output storage is unavailable"

/// Make a new content id for `session`, owned by the calling process.
pub fn create(home: String, session: String) -> Result(String, String) {
  guarded(fn() {
    locked(home, fn() {
      let directory = directory(home)
      let made = make_dir(directory)
      case made == ok(), error_reason(made) == atom.to_dynamic(atom("eexist")) {
        True, _ -> {
          let assert True = change_mode(directory, 0o700) == ok()
          Nil
        }
        False, True -> {
          let assert True = is_dir(directory)
          Nil
        }
        False, False -> panic as "active output directory not made"
      }
      case meta_count(home) < meta_limit {
        True -> Nil
        False -> {
          cleanup(home)
          let assert True = meta_count(home) < meta_limit
          Nil
        }
      }
      let id = digest.hex(crypto.strong_random_bytes(16))
      save(
        meta_path(home, id),
        new_meta(session, process.self(), instance(), 0),
      )
      case
        write_file_modes(data_path(home, id), <<>>, [atom("exclusive")]) == ok()
      {
        True -> {
          let assert True = change_mode(data_path(home, id), 0o600) == ok()
          Ok(id)
        }
        False -> {
          let _ = delete(meta_path(home, id))
          panic as "active output data not made"
        }
      }
    })
  })
}

fn meta_count(home: String) -> Int {
  let assert Ok(names) = list_dir(directory(home))
  list.count(names, fn(name) { extension(name) == ".meta" })
}

/// Store the bytes of `text` beyond what is already stored at `offset`. A
/// capture can flush its pending buffer without returning replacement actor
/// state, so a repeated prefix is skipped.
pub fn append(
  home: String,
  id: String,
  offset: Int,
  text: String,
) -> Result(Nil, String) {
  let text = bit_array.from_string(text)
  case text {
    <<>> -> Ok(Nil)
    _ ->
      guarded(fn() {
        locked(home, fn() {
          let assert True = valid_id(id)
          let existing = file_size(data_path(home, id))
          let assert True = existing >= offset
          let skip = int.max(0, existing - offset)
          let length = bit_array.byte_size(text)
          case skip >= length {
            True -> Ok(Nil)
            False -> {
              let assert Ok(suffix) = bit_array.slice(text, skip, length - skip)
              let size = bit_array.byte_size(suffix)
              let current = usage(home)
              let base = case current + size <= disk {
                True -> current
                False -> {
                  cleanup(home)
                  usage(home)
                }
              }
              let reserved = base + size
              let assert True = reserved <= disk
              save(usage_path(home), reserved)
              case
                write_file_modes(data_path(home, id), suffix, [
                  atom("append"),
                  atom("binary"),
                ])
                == ok()
              {
                True -> Ok(Nil)
                False -> {
                  let after = file_size(data_path(home, id))
                  save(usage_path(home), base + after - existing)
                  panic as "active output not appended"
                }
              }
            }
          }
        })
      })
  }
}

/// Keep `id` readable for `session` for the lease period.
pub fn lease(home: String, session: String, id: String) -> Result(Nil, String) {
  guarded(fn() {
    locked(home, fn() {
      let meta = metadata(home, id)
      let assert True = meta_session(meta) == session
      save(
        meta_path(home, id),
        map_put(atom("expires"), clock.system_ms() + lease_ms, meta),
      )
      Ok(Nil)
    })
  })
}

/// The owner is done with `id`. A leased content stays until its lease ends.
/// Otherwise it goes now.
pub fn release(home: String, id: String) -> Nil {
  let _ =
    protect.attempt(fn() {
      locked(home, fn() {
        let meta = metadata(home, id)
        case meta_expires(meta) > clock.system_ms() {
          True ->
            save(
              meta_path(home, id),
              map_put(atom("owner"), atom.to_dynamic(atom("none")), meta),
            )
          False -> delete_content(home, id)
        }
      })
    })
  Nil
}

type ReadFailure {
  Expired
  Unreadable
}

/// At most `limit` bytes of `id` from `offset`, ending on a UTF-8 boundary
/// and not past `cutoff`: the text, where it ends, and whether that is the
/// cutoff.
pub fn read(
  home: String,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
  cutoff: Int,
) -> Result(#(String, Int, Bool), String) {
  let outcome =
    protect.attempt(fn() {
      let assert True = valid_id(id)
      let assert True = offset >= 0 && offset <= cutoff
      let assert True = limit > 0 && limit <= read_limit
      let opened =
        locked(home, fn() {
          use meta <- result.try(read_metadata(home, id))
          case
            meta_session(meta) == session
            && meta_expires(meta) > clock.system_ms()
          {
            False -> Error(Expired)
            True -> {
              let assert True = cutoff <= file_size(data_path(home, id))
              let assert Ok(file) =
                open(data_path(home, id), [Read, Binary, Raw])
              Ok(file)
            }
          }
        })
      use file <- result.try(opened)
      let answer = pread(file, offset, int.min(limit + 4, cutoff - offset))
      let _ = close(file)
      let bytes = case answer == atom.to_dynamic(atom("eof")) {
        True -> ""
        False -> {
          let assert Ok(bytes) =
            decode.run(answer, decode.at([1], text_bytes()))
          bytes
        }
      }
      let assert Ok(#(text, next, _)) =
        http_api.content_slice(
          bytes,
          0,
          int.min(limit, string.byte_size(bytes)),
        )
      Ok(#(text, offset + next, offset + next == cutoff))
    })
  case outcome {
    Ok(Ok(slice)) -> Ok(slice)
    Ok(Error(Expired)) -> Error("active_output_expired")
    Ok(Error(Unreadable)) | Error(_) ->
      Error("active output content is unavailable")
  }
}

/// The first sweep after start removes everything no live owner holds and
/// recounts usage. Later sweeps find candidates outside the writer lock and
/// recheck each while deleting, so a renewed lease wins the race.
pub fn maintenance(home: String) -> Nil {
  let recovered = #(atom("albedo_active_output"), atom("recovered"), home)
  let _ =
    protect.attempt(fn() {
      case get_recovered(recovered, False) {
        False ->
          locked(home, fn() {
            cleanup(home)
            case is_dir(directory(home)) {
              True -> save(usage_path(home), disk_bytes(home))
              False -> Nil
            }
            let _ = put_recovered(recovered, True)
            Nil
          })
        True ->
          case list_dir(directory(home)) {
            Ok(names) ->
              list.each(names, fn(name) {
                let _ =
                  protect.attempt(fn() {
                    case removable(home, name) {
                      True -> locked(home, fn() { cleanup_file(home, name) })
                      False -> Nil
                    }
                  })
                Nil
              })
            Error(_) -> Nil
          }
      }
    })
  Nil
}

/// Remove every content of `session`.
pub fn revoke(home: String, session: String) -> Nil {
  let _ =
    protect.attempt(fn() {
      locked(home, fn() {
        let assert Ok(names) = list_dir(directory(home))
        list.each(names, fn(name) {
          case extension(name) == ".meta" {
            True -> {
              let id = rootname(name)
              case meta_session(metadata(home, id)) == session {
                True -> delete_content(home, id)
                False -> Nil
              }
            }
            False -> Nil
          }
        })
      })
    })
  Nil
}

// ---- cleanup --------------------------------------------------------------------

fn cleanup(home: String) -> Nil {
  case list_dir(directory(home)) {
    Ok(names) ->
      list.each(names, fn(name) {
        let _ = protect.attempt(fn() { cleanup_file(home, name) })
        Nil
      })
    Error(_) -> Nil
  }
}

/// Whether nothing holds `name`: a `.meta` whose owner is gone and whose lease
/// has ended, a `.data` without its `.meta`, or a temporary file.
fn removable(home: String, name: String) -> Bool {
  case extension(name) {
    ".meta" -> {
      let meta = metadata(home, rootname(name))
      let owner = map_get_strict(atom("owner"), meta)
      let alive =
        map_get(atom("instance"), meta, atom.to_dynamic(atom("none")))
        == instance()
        && is_pid(owner)
        && process.is_alive(unsafe_pid(owner))
      !alive && meta_expires(meta) <= clock.system_ms()
    }
    ".data" -> {
      let id = rootname(name)
      let assert True = valid_id(id)
      !is_file(meta_path(home, id))
    }
    ".tmp" -> True
    _ -> False
  }
}

fn cleanup_file(home: String, name: String) -> Nil {
  case removable(home, name) {
    False -> Nil
    True ->
      case extension(name) {
        ".tmp" -> {
          let _ = delete(join(directory(home), name))
          Nil
        }
        _ -> delete_content(home, rootname(name))
      }
  }
}

fn delete_content(home: String, id: String) -> Nil {
  let bytes = case read_file_info(data_path(home, id)) {
    Ok(info) -> info_size(info)
    Error(_) -> 0
  }
  let total = usage(home)
  let deleted = delete(data_path(home, id))
  case
    deleted == ok(),
    error_reason(deleted) == atom.to_dynamic(atom("enoent"))
  {
    True, _ -> save(usage_path(home), int.max(0, total - bytes))
    False, True -> Nil
    False, False -> panic as "active output data not deleted"
  }
  let deleted = delete(meta_path(home, id))
  case
    deleted == ok() || error_reason(deleted) == atom.to_dynamic(atom("enoent"))
  {
    True -> Nil
    False -> panic as "active output lease not deleted"
  }
}

fn disk_bytes(home: String) -> Int {
  case list_dir(directory(home)) {
    Ok(names) ->
      names
      |> list.filter(fn(name) { extension(name) == ".data" })
      |> list.map(fn(name) {
        case read_file_info(join(directory(home), name)) {
          Ok(info) -> info_size(info)
          Error(_) -> 0
        }
      })
      |> int.sum
    Error(reason) -> {
      let assert True = reason == atom.to_dynamic(atom("enoent"))
      0
    }
  }
}

fn usage(home: String) -> Int {
  case read_file(usage_path(home)) {
    Ok(bytes) -> {
      let assert Ok(total) =
        decode.run(binary_to_term(bytes, [atom("safe")]), decode.int)
      total
    }
    Error(reason) -> {
      let assert True = reason == atom.to_dynamic(atom("enoent"))
      disk_bytes(home)
    }
  }
}

// ---- metadata -------------------------------------------------------------------

fn new_meta(
  session: String,
  owner: Pid,
  instance: Dynamic,
  expires: Int,
) -> Dynamic {
  empty_map()
  |> map_put(atom("session"), session, _)
  |> map_put(atom("owner"), owner, _)
  |> map_put(atom("instance"), instance, _)
  |> map_put(atom("expires"), expires, _)
}

fn metadata(home: String, id: String) -> Dynamic {
  let assert True = valid_id(id)
  let assert Ok(bytes) = read_file(meta_path(home, id))
  binary_to_term(bytes, [atom("safe")])
}

fn read_metadata(home: String, id: String) -> Result(Dynamic, ReadFailure) {
  case read_file(meta_path(home, id)) {
    Ok(bytes) -> Ok(binary_to_term(bytes, [atom("safe")]))
    Error(reason) ->
      case reason == atom.to_dynamic(atom("enoent")) {
        True -> Error(Expired)
        False -> Error(Unreadable)
      }
  }
}

fn meta_session(meta: Dynamic) -> String {
  let assert Ok(session) =
    decode.run(map_get_strict(atom("session"), meta), decode.string)
  session
}

fn meta_expires(meta: Dynamic) -> Int {
  let assert Ok(expires) =
    decode.run(map_get_strict(atom("expires"), meta), decode.int)
  expires
}

/// Write `value` as an external term through a private temporary file.
fn save(path: String, value: a) -> Nil {
  let temporary = path <> ".tmp"
  let assert True = write_file(temporary, <<>>) == ok()
  let assert True = change_mode(temporary, 0o600) == ok()
  let assert True = write_file(temporary, term_to_binary(value)) == ok()
  let assert True = rename(temporary, path) == ok()
  Nil
}

/// One rarely installed immutable token distinguishes owner pids across VMs.
fn instance() -> Dynamic {
  let key = #(atom("albedo_active_output"), atom("instance"))
  let none = atom.to_dynamic(atom("none"))
  case get_instance(key, none) {
    found if found == none ->
      trans(#(key, process.self()), fn() {
        case get_instance(key, none) {
          found if found == none -> {
            let id = to_dynamic(crypto.strong_random_bytes(16))
            let _ = put_instance(key, id)
            id
          }
          found -> found
        }
      })
    found -> found
  }
}

// ---- helpers --------------------------------------------------------------------

// Keys are plain tuples, so the lock ids and persistent terms keep the names
// the native module used: `{{albedo_active_output, Home}, Pid}`,
// `{albedo_active_output, instance}` and
// `{albedo_active_output, recovered, Home}`.
type InstanceKey =
  #(Atom, Atom)

type Recovered =
  #(Atom, Atom, String)

fn locked(home: String, run: fn() -> a) -> a {
  trans(#(#(atom("albedo_active_output"), home), process.self()), run)
}

fn guarded(run: fn() -> Result(a, String)) -> Result(a, String) {
  case protect.attempt(run) {
    Ok(result) -> result
    Error(_) -> Error(unavailable)
  }
}

fn directory(home: String) -> String {
  join(home, "active-output")
}

fn data_path(home: String, id: String) -> String {
  join(directory(home), id <> ".data")
}

fn meta_path(home: String, id: String) -> String {
  join(directory(home), id <> ".meta")
}

fn usage_path(home: String) -> String {
  join(directory(home), "usage.etf")
}

fn valid_id(id: String) -> Bool {
  string.byte_size(id) == 32
  && list.all(string.to_graphemes(id), fn(character) {
    string.contains("0123456789abcdef", character)
  })
}

fn file_size(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  info_size(info)
}

/// Field 1 of OTP's `#file_info{}` record.
fn info_size(info: Dynamic) -> Int {
  let assert Ok(size) = decode.run(info, decode.at([1], decode.int))
  size
}

fn text_bytes() -> decode.Decoder(String) {
  decode.bit_array |> decode.map(unsafe_text)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom("ok"))
}

fn atom(name: String) -> Atom {
  atom.create(name)
}

/// `Reason` of `{error, Reason}`, or the answer itself.
fn error_reason(answer: Dynamic) -> Dynamic {
  decode.run(answer, decode.at([1], decode.dynamic)) |> result.unwrap(answer)
}

type File

type Mode {
  Read
  Binary
  Raw
}

@external(erlang, "global", "trans")
fn trans(id: #(key, Pid), run: fn() -> a) -> a

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "extension")
fn extension(name: String) -> String

@external(erlang, "filename", "rootname")
fn rootname(name: String) -> String

@external(erlang, "file", "list_dir")
fn list_dir_raw(directory: String) -> Result(List(Dynamic), Dynamic)

fn list_dir(directory: String) -> Result(List(String), Dynamic) {
  list_dir_raw(directory) |> result.map(list.map(_, characters_to_binary))
}

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(name: Dynamic) -> String

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file_modes(path: String, bytes: BitArray, modes: List(Atom)) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "pread")
fn pread(file: File, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close(file: File) -> Dynamic

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(Atom)) -> Dynamic

@external(erlang, "maps", "new")
fn empty_map() -> Dynamic

@external(erlang, "maps", "put")
fn map_put(key: Atom, value: a, map: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get(key: Atom, map: Dynamic, default: Dynamic) -> Dynamic

@external(erlang, "maps", "get")
fn map_get_strict(key: Atom, map: Dynamic) -> Dynamic

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> Pid

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get_recovered(key: Recovered, default: Bool) -> Bool

@external(erlang, "persistent_term", "put")
fn put_recovered(key: Recovered, value: Bool) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get_instance(key: InstanceKey, default: Dynamic) -> Dynamic

@external(erlang, "persistent_term", "put")
fn put_instance(key: InstanceKey, value: Dynamic) -> Dynamic
