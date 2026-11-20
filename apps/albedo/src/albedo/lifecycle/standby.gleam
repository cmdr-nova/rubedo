//// Standby policy: the sealed build it serves, its advertisement record,
//// the code it loads, whether a CLI's handover request fits the started VM,
//// the environment the daemon then runs with, the idle timeout, and the
//// flush marks in the relayed output. standby_handover.gleam owns the order
//// of those steps, the socket, the descriptor ports, the relay process and
//// the halts.

import albedo/lifecycle/build_identity
import albedo_clock
import albedo_env
import albedo_ports
import albedo_sdk/priv
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_idle_seconds = 600

/// The digest of this build, when the builder sealed it and the seal matches
/// the tree. A standby serves only a sealed build.
pub fn sealed_digest() -> Result(String, Nil) {
  use app_dir <- result.try(build_identity.app_dir())
  use sealed <- result.try(build_identity.read_seal(app_dir))
  case build_identity.build_digest() == sealed {
    True -> Ok(sealed)
    False -> Error(Nil)
  }
}

/// Only this user reaches the socket. The CLI made `base` 0700, and the
/// standby checks it still is, owned by whoever owns `probe`, a file it
/// wrote.
pub fn owned(base: String, probe: String) -> Bool {
  case read_link_info(base), read_file_info(probe) {
    Ok(directory), Ok(file) ->
      field(directory, 2) == atom.to_dynamic(atom.create("directory"))
      && field(directory, 12) == field(file, 12)
      && case decode.run(field(directory, 7), decode.int) {
        Ok(mode) -> int.bitwise_and(mode, 0o077) == 0
        Error(_) -> False
      }
    _, _ -> False
  }
}

fn field(info: Dynamic, index: Int) -> Dynamic {
  decode.run(info, decode.at([index], decode.dynamic))
  |> result.unwrap(to_dynamic(Nil))
}

/// Whether another live standby already advertises this build in `record`.
pub fn live_record(record: String) -> Bool {
  case record_pid(record) {
    Ok(pid) -> alive(pid)
    Error(Nil) -> False
  }
}

/// The `pid` an advertisement record names.
pub fn record_pid(record: String) -> Result(Int, Nil) {
  use bytes <- result.try(read_file(record) |> result.replace_error(Nil))
  use text <- result.try(bit_array.to_string(bytes))
  json.parse(text, decode.at(["pid"], decode.int))
  |> result.replace_error(Nil)
}

fn alive(pid: Int) -> Bool {
  let port =
    albedo_ports.open("/bin/sh", [
      albedo_ports.Args(["-c", "kill -0 " <> int.to_string(pid)]),
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
      albedo_ports.StderrToStdout,
    ])
  await_status(port, albedo_clock.monotonic_ms() + 5000)
}

fn await_status(port: Port, deadline: Int) -> Bool {
  case
    albedo_ports.next(port, int.max(0, deadline - albedo_clock.monotonic_ms()))
  {
    Ok(albedo_ports.Exited(status)) -> status == 0
    Ok(_) -> await_status(port, deadline)
    Error(Nil) -> False
  }
}

/// Advertise this standby: its pid, build and socket, written beside
/// `record` and renamed into place.
pub fn write_record(
  record: String,
  socket: String,
  digest: String,
  pid: String,
) -> Result(Nil, Nil) {
  let assert Ok(os_pid) = int.parse(pid) as "os pid is not a number"
  let body =
    json.object([
      #("pid", json.int(os_pid)),
      #("digest", json.string(digest)),
      #("socket", json.string(socket)),
    ])
    |> json.to_string
  let temporary = record <> "." <> pid
  let assert True = write_file(temporary, body) == ok() as "record not written"
  case rename(temporary, record) == ok() {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

/// Load the modules a ready daemon has loaded and those its post-ready warm
/// loads, both recorded by test/manual/record_boot_modules.py, so the daemon
/// that follows loads almost nothing before ready and ends up with the code a
/// cold one has. Loading runs no module code that could capture the
/// environment. Loading everything at once keeps about 30 MB more of the
/// loader's peak, and batches of eight take as long.
pub fn load_code() -> Nil {
  ["ready-modules.txt", "boot-modules.txt"]
  |> list.flat_map(manifest)
  |> list.unique
  |> list.sort(fn(left, right) {
    string.compare(atom.to_string(left), atom.to_string(right))
  })
  |> load_batches
}

fn load_batches(modules: List(Atom)) -> Nil {
  case modules {
    [] -> Nil
    _ -> {
      let #(batch, rest) = list.split(modules, 8)
      let _ = ensure_modules_loaded(batch)
      load_batches(rest)
    }
  }
}

fn manifest(name: String) -> List(Atom) {
  case read_manifest(priv.path([name])) {
    Ok(bytes) ->
      split_lines(bytes, <<"\n">>, [atom.create("global")])
      |> list.filter(fn(line) { line != <<>> })
      |> list.map(binary_to_atom)
    Error(_) -> []
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// How long a standby waits for a CLI, from `ALBEDO_STANDBY_IDLE` seconds.
pub fn idle_ms() -> Int {
  let seconds = case albedo_env.lookup("ALBEDO_STANDBY_IDLE") {
    Some(text) ->
      case int.parse(text) {
        Ok(seconds) if seconds > 0 -> seconds
        _ -> default_idle_seconds
      }
    None -> default_idle_seconds
  }
  seconds * 1000
}

type Request {
  Request(
    digest: String,
    max_fds: Dynamic,
    env: Dict(String, String),
    cwd: String,
  )
}

/// What the cold launch would have given the daemon, and its working
/// directory, or why the request differs in a way the started VM cannot
/// follow. `started` is this VM's environment before the handover, and
/// `launched` the one the CLI started this standby with, before the launcher
/// scripts changed it.
pub fn environment(
  request: Dynamic,
  digest: String,
  started: List(Charlist),
  launched: Dynamic,
) -> Result(#(List(#(String, String)), String), String) {
  let decoder = {
    use digest <- decode.field("digest", decode.string)
    use max_fds <- decode.field("max_fds", decode.dynamic)
    use env <- decode.field("env", decode.dict(decode.string, decode.string))
    use cwd <- decode.field("cwd", decode.string)
    decode.success(Request(digest:, max_fds:, env:, cwd:))
  }
  case decode.run(request, decoder) {
    Ok(request) if request.digest == digest ->
      case inspect_home(request.env), request.max_fds == max_fds() {
        False, _ -> Error("inspection needs the VM's -home")
        True, True -> {
          let current =
            started
            |> list.filter_map(fn(entry) {
              string.split_once(charlist.to_string(entry), "=")
            })
            |> dict.from_list
          let assert Ok(launched) =
            decode.run(launched, decode.dict(decode.string, decode.string))
            as "launch environment is not a string map"
          merge(request.env, current, launched)
          |> result.map(fn(environment) { #(environment, request.cwd) })
        }
        True, False -> Error("open file limit differs")
      }
    _ ->
      case decode.run(request, decode.at(["digest"], decode.dynamic)) {
        Ok(_) -> Error("build differs")
        Error(_) -> Error("malformed request")
      }
  }
}

/// The VM fixed its `-home` argument at start, and distribution reads the
/// cookie file there. Inspection must find it under the daemon's own HOME.
fn inspect_home(given: Dict(String, String)) -> Bool {
  case dict.has_key(given, "ALBEDO_INSPECT") {
    False -> True
    True -> {
      let home = dict.get(given, "HOME") |> result.unwrap("")
      let expected = #(atom.create("ok"), [[charlist.from_string(home)]])
      init_argument(atom.create("home")) == to_dynamic(expected)
    }
  }
}

fn max_fds() -> Dynamic {
  let assert [first, ..] = check_io(atom.create("check_io"))
  proplist_value(atom.create("max_fds"), first)
}

/// The environment a cold launch would have given the daemon, sorted by
/// name: `given` is the CLI's environment now, `launched` the one it started
/// this standby with, and `current` what the launcher scripts made of
/// `launched`. Each change the scripts made (a value left, prepended to,
/// added, or removed) is carried over to `given`; a change it cannot carry,
/// or an `ERL_` variable that differs, is an error naming the variable.
pub fn merge(
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(List(#(String, String)), String) {
  list.flatten([dict.keys(given), dict.keys(current), dict.keys(launched)])
  |> list.unique
  |> list.sort(string.compare)
  |> list.try_fold([], fn(kept, key) {
    case variable(key, given, current, launched) {
      Ok(Some(pair)) -> Ok([pair, ..kept])
      Ok(None) -> Ok(kept)
      Error(Nil) -> Error("environment differs: " <> key)
    }
  })
  |> result.map(list.reverse)
}

/// `given` is the CLI's environment now, `launched` the one it started this
/// standby with, and `current` what the launcher scripts made of `launched`.
fn variable(
  key: String,
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(Option(#(String, String)), Nil) {
  case key {
    "ALBEDO_STANDBY_SERVE" | "ALBEDO_STANDBY_ENV" -> Ok(None)
    "ERL_" <> _ ->
      case dict.get(given, key) == dict.get(launched, key) {
        True -> Ok(keep(key, current))
        False -> Error(Nil)
      }
    "BINDIR" | "ROOTDIR" | "EMU" | "PROGNAME" -> Ok(keep(key, current))
    _ ->
      case
        dict.get(launched, key),
        dict.get(current, key),
        dict.get(given, key)
      {
        Ok(value), Ok(same), Ok(new) if same == value -> Ok(Some(#(key, new)))
        Ok(value), Ok(same), Error(Nil) if same == value -> Ok(None)
        Ok(value), Ok(changed), wanted -> {
          let prefix = byte_size(changed) - byte_size(value)
          let prepended =
            prefix > 0
            && binary_part(changed, prefix, byte_size(value)) == value
          case prepended, wanted {
            True, Ok(new) ->
              Ok(Some(#(key, binary_part(changed, 0, prefix) <> new)))
            _, _ if wanted == Ok(value) -> Ok(Some(#(key, changed)))
            _, _ -> Error(Nil)
          }
        }
        Ok(_), Error(Nil), _ -> Ok(None)
        Error(Nil), Ok(added), Error(Nil) -> Ok(Some(#(key, added)))
        Error(Nil), Ok(_), Ok(_) -> Error(Nil)
        Error(Nil), Error(Nil), Ok(new) -> Ok(Some(#(key, new)))
        Error(Nil), Error(Nil), Error(Nil) -> Ok(None)
      }
  }
}

fn keep(
  key: String,
  current: Dict(String, String),
) -> Option(#(String, String)) {
  case dict.get(current, key) {
    Ok(value) -> Some(#(key, value))
    Error(Nil) -> None
  }
}

fn byte_size(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

// ---- flush marks ----------------------------------------------------------------

const token_bytes = 32

/// A run of relayed output, or a flush mark's token.
pub type Piece {
  Output(BitArray)
  Mark(BitArray)
}

/// The pieces of `data` up to its last complete flush mark, and the bytes
/// held back for the next read: a mark cut by a read boundary, or a tail
/// that could begin one.
pub fn split_marks(data: BitArray) -> #(List(Piece), BitArray) {
  split_loop(data, [])
}

fn split_loop(data: BitArray, pieces: List(Piece)) -> #(List(Piece), BitArray) {
  let mark = mark()
  let size = bit_array.byte_size(data)
  let whole = bit_array.byte_size(mark) + token_bytes + 1
  case decode.run(binary_match(data, mark), decode.at([0], decode.int)) {
    Ok(at) if size - at >= whole -> {
      let assert Ok(before) = bit_array.slice(data, 0, at)
      let assert Ok(after) =
        bit_array.slice(
          data,
          at + bit_array.byte_size(mark),
          size - at - bit_array.byte_size(mark),
        )
      case after {
        <<token:bytes-size(token_bytes), 0, rest:bytes>> ->
          split_loop(rest, [Mark(token), Output(before), ..pieces])
        // Output that only looks like a mark's start is output. Searching
        // resumes one byte on, so a real mark inside it is still found.
        _ -> {
          let assert Ok(rest) = bit_array.slice(data, at + 1, size - at - 1)
          let assert Ok(start) = bit_array.slice(data, 0, at + 1)
          split_loop(rest, [Output(start), ..pieces])
        }
      }
    }
    Ok(at) -> {
      let assert Ok(before) = bit_array.slice(data, 0, at)
      let assert Ok(held) = bit_array.slice(data, at, size - at)
      #(list.reverse([Output(before), ..pieces]), held)
    }
    Error(_) -> {
      let held = partial_mark(data, mark)
      let assert Ok(before) = bit_array.slice(data, 0, size - held)
      let assert Ok(rest) = bit_array.slice(data, size - held, held)
      #(list.reverse([Output(before), ..pieces]), rest)
    }
  }
}

/// How many trailing bytes could begin a mark.
fn partial_mark(data: BitArray, mark: BitArray) -> Int {
  let size = bit_array.byte_size(data)
  longest_prefix(data, mark, size, int.min(bit_array.byte_size(mark) - 1, size))
}

fn longest_prefix(
  data: BitArray,
  mark: BitArray,
  size: Int,
  length: Int,
) -> Int {
  case length > 0 {
    False -> 0
    True ->
      case
        bit_array.slice(data, size - length, length)
        == bit_array.slice(mark, 0, length)
      {
        True -> length
        False -> longest_prefix(data, mark, size, length - 1)
      }
  }
}

/// The flush mark's prefix. The daemon writes it, a token and a zero byte to
/// standard error. The relay answers the token's waiter once everything
/// before the mark is written.
pub fn mark() -> BitArray {
  <<0, "albedo-standby-flush ":utf8>>
}

@external(erlang, "binary", "match")
fn binary_match(subject: BitArray, pattern: BitArray) -> Dynamic

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "erlang", "system_info")
fn check_io(item: Atom) -> List(Dynamic)

@external(erlang, "proplists", "get_value")
fn proplist_value(key: Atom, list: Dynamic) -> Dynamic

@external(erlang, "init", "get_argument")
fn init_argument(name: Atom) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "file", "read_link_info")
fn read_link_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "read_file")
fn read_manifest(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "binary", "split")
fn split_lines(
  bytes: BitArray,
  pattern: BitArray,
  options: List(Atom),
) -> List(BitArray)

@external(erlang, "erlang", "binary_to_atom")
fn binary_to_atom(name: BitArray) -> Atom

@external(erlang, "code", "ensure_modules_loaded")
fn ensure_modules_loaded(modules: List(Atom)) -> Dynamic
