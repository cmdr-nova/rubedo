//// The daemon process on its host: home and token defaults, the
//// `daemon.json` record, loopback ports, the parent watch, and the halt.

import albedo/lifecycle/boot_code
import albedo/lifecycle/build_identity
import albedo/lifecycle/standby_handover
import albedo_bytes/digest
import albedo_env
import albedo_json
import albedo_ports
import albedo_protect
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// The home and bearer token this daemon serves, including on a direct
/// start. The home is made private to its owner. A token from
/// `ALBEDO_TOKEN` must be at least 32 bytes.
pub fn defaults() -> Result(#(String, String), String) {
  let failed = fn(reason) { "daemon defaults failed: error:" <> reason }
  use home <- result.try(case albedo_env.get("ALBEDO_HOME") {
    "" -> home_default() |> result.replace_error(failed("badarg"))
    specified -> Ok(absname(specified))
  })
  use _ <- result.try(
    ensure_dir(join(home, "daemon.lock"))
    |> posix
    |> result.map_error(fn(reason) { failed(badmatch(reason)) }),
  )
  use _ <- result.try(
    change_mode(home, 0o700)
    |> posix
    |> result.map_error(fn(reason) { failed(badmatch(reason)) }),
  )
  use token <- result.try(case albedo_env.get("ALBEDO_TOKEN") {
    "" -> Ok(digest.hex(crypto.strong_random_bytes(32)))
    supplied ->
      case bit_array.byte_size(<<supplied:utf8>>) >= 32 {
        True -> Ok(supplied)
        False -> Error(failed("token_too_short"))
      }
  })
  Ok(#(home, token))
}

fn badmatch(reason: String) -> String {
  "{badmatch,{error," <> reason <> "}}"
}

/// The home a daemon uses when `ALBEDO_HOME` is unset: `~/.albedo`, absolute.
pub fn default_home() -> String {
  let assert Ok(home) = home_default() as "HOME is unset"
  home
}

fn home_default() -> Result(String, Nil) {
  case albedo_env.lookup("HOME") {
    Some(home) -> Ok(absname(join(home, ".albedo")))
    None -> Error(Nil)
  }
}

/// Report that another daemon or maintenance command holds `home`, tell a
/// waiting CLI, and halt with status 75.
pub fn refuse_home(home: String) -> Nil {
  refuse(
    "storage is in use by another albedo daemon or maintenance command for ALBEDO_HOME="
      <> home,
    75,
  )
}

/// Report that this build cannot read its home's storage, tell a waiting
/// CLI, and halt with status 78 (EX_CONFIG): a retry fails the same way until
/// albedo is updated or the home restored.
pub fn refuse_storage(message: String) -> Nil {
  refuse(message, 78)
}

fn refuse(message: String, status: Int) -> Nil {
  io.println_error(message)
  standby_handover.flush()
  standby_handover.exiting(status)
  halt(status)
}

/// A loopback port nothing listens on, which the OS just picked.
pub fn free_port() -> Int {
  let assert Ok(socket) = listen(0, [Ip(Loopback), Reuseaddr(True)])
    as "no loopback port is free"
  let assert Ok(port) = socket_port(socket) as "listener has no port"
  let assert True = close_socket(socket) == ok() as "listener did not close"
  port
}

/// A port that will not bind, and why.
pub type BindFailure {
  AddressInUse
  Unbindable(reason: String)
}

/// Why a loopback port will not take a listener, binding it the way the
/// listener does.
pub fn bind_failure(port: Int) -> Result(Nil, BindFailure) {
  case listen(port, [Ip(Loopback), Reuseaddr(True)]) {
    Ok(socket) -> {
      let assert True = close_socket(socket) == ok() as "listener did not close"
      Ok(Nil)
    }
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("eaddrinuse")) {
        True -> Error(AddressInUse)
        False ->
          Error(Unbindable(characters_to_binary(format_inet_error(reason))))
      }
  }
}

/// Whether `path` is an absolute path to a directory.
pub fn directory(path: String) -> Bool {
  pathtype(path) == atom.create("absolute") && is_dir(path)
}

/// This VM's OS process id.
pub fn os_pid() -> Int {
  let assert Ok(pid) = int.parse(charlist.to_string(getpid()))
    as "os pid is not a number"
  pid
}

/// Publish readiness: this daemon's pid, ports, token and build in
/// `daemon.json`.
pub fn ready(
  home: String,
  port: Int,
  webhook_port: Int,
  token: String,
) -> Result(Nil, String) {
  let build = case albedo_env.lookup("ALBEDO_BUILD") {
    Some(build) -> [#("build", json.string(build))]
    None -> []
  }
  let digest = case build_identity.build_digest() {
    "" -> []
    digest -> [#("digest", json.string(digest))]
  }
  [
    #("pid", json.int(os_pid())),
    #("port", json.int(port)),
    #("webhook_port", json.int(webhook_port)),
    #("token", json.string(token)),
    #("version", json.int(4)),
    ..list.append(build, digest)
  ]
  |> json.object
  |> json.to_string
  |> write_record(home, _)
}

/// The intake port `daemon.json` still records from this home's last daemon.
pub fn recorded_webhook_port(home: String) -> Result(Int, Nil) {
  use bytes <- result.try(
    read_file(join(home, "daemon.json")) |> result.replace_error(Nil),
  )
  use text <- result.try(bit_array.to_string(bytes))
  case json.parse(text, decode.at(["webhook_port"], decode.int)) {
    Ok(port) if port > 0 && port <= 65_535 -> Ok(port)
    _ -> Error(Nil)
  }
}

/// `daemon.json` without the intake port, once no listener holds it. A
/// record that is not a JSON object raises, as a corrupted home.
pub fn forget_webhook_port(home: String) -> Nil {
  case read_file(join(home, "daemon.json")) {
    Ok(bytes) -> {
      let record = map_remove("webhook_port", json_decode(bytes))
      let _ = write_record(home, albedo_json.encode(record))
      Nil
    }
    Error(_) -> Nil
  }
}

fn write_record(home: String, text: String) -> Result(Nil, String) {
  let file = join(home, "daemon.json")
  let temporary = file <> ".tmp"
  use _ <- result.try(
    write_file(temporary, text, [atom.create("write"), atom.create("sync")])
    |> posix,
  )
  use _ <- result.try(change_mode(temporary, 0o600) |> posix)
  rename(temporary, file) |> posix
}

/// Keep the home lock connection reachable from the calling process. A
/// collected connection closes and releases the lock.
pub fn hold(connection: a) -> Nil {
  let _ = put(atom.create("albedo_home_lock"), connection)
  Nil
}

/// Stop when the process named by `parent` exits, so a killed test runner
/// cannot leave its detached daemon behind, and say so in the log. The shell
/// loop also ends if this VM dies first.
pub fn watch_parent(parent: String) -> Nil {
  watch_parent_with(parent, fn(line) {
    io.println_error(line)
    boot_code.cleanup()
    init_stop()
  })
}

/// `watch_parent`, calling `stop` with the line to log once the parent is
/// gone or the watch ends. Nothing is watched unless `parent` is a pid.
pub fn watch_parent_with(parent: String, stop: fn(String) -> Nil) -> Nil {
  case int.parse(parent) {
    Ok(pid) if pid > 0 -> {
      let script =
        "while kill -0 "
        <> int.to_string(pid)
        <> " 2>/dev/null && kill -0 $PPID 2>/dev/null; do sleep 1; done"
      process.spawn_unlinked(fn() {
        let port =
          albedo_ports.open("/bin/sh", [
            albedo_ports.Args(["-c", script]),
            albedo_ports.ExitStatus,
            albedo_ports.Hide,
          ])
        stop(case albedo_ports.exit_status(port) {
          0 ->
            "stopping: parent process "
            <> int.to_string(pid)
            <> " (ALBEDO_PARENT_PID) exited"
          status ->
            "stopping: the watch on parent process "
            <> int.to_string(pid)
            <> " ended with status "
            <> int.to_string(status)
        })
      })
      Nil
    }
    _ -> Nil
  }
}

/// Halt once the drain has closed every session, kernel and store.
///
/// `init:stop()` would still take the VM down application by application, and
/// kernel's `user_sup` sleeps a flat second in `terminate/2` so buffered output
/// can drain. Only the logger buffers here, since io requests answer once
/// written, so flush its handlers and halt, which also flushes the ports.
/// `cpu_sup` is stopped first, which tells its port program to quit.
/// Otherwise the program reports the VM's disappearance into the log.
pub fn shutdown() -> Nil {
  // The code snapshot goes last, just before the halt: a module first loaded
  // after it, such as the formatter a caught crash is described with, has
  // nowhere left to load from once a package upgrade deleted the install.
  // And the VM halts however the steps before it end.
  albedo_protect.finally(
    run: fn() {
      let _ =
        albedo_protect.attempt(fn() {
          terminate_child(atom.create("os_mon_sup"), atom.create("cpu_sup"))
        })
      let handler_id = std_handler()
      list.each(handler_config(), fn(handler) {
        case decode.run(handler, handler_id) {
          Ok(id) -> {
            let _ = filesync(id)
            Nil
          }
          Error(_) -> Nil
        }
      })
      standby_handover.flush()
    },
    after: fn() {
      boot_code.cleanup()
      halt(0)
    },
  )
}

/// The id of a `logger_std_h` handler configuration.
fn std_handler() -> decode.Decoder(Dynamic) {
  use module <- decode.field(atom.create("module"), atom.decoder())
  use id <- decode.field(atom.create("id"), decode.dynamic)
  case atom.to_string(module) {
    "logger_std_h" -> decode.success(id)
    _ -> decode.failure(id, "logger_std_h")
  }
}

/// `ok`, or the posix reason of `{error, Reason}`.
fn posix(answer: Dynamic) -> Result(Nil, String) {
  case answer == ok() {
    True -> Ok(Nil)
    False ->
      Error(
        decode.run(answer, decode.at([1], decode.dynamic))
        |> result.unwrap(answer)
        |> atom_to_binary,
      )
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// `gen_tcp:listen` options, spelled as the Erlang terms they encode.
type ListenOption {
  Ip(Address)
  Reuseaddr(Bool)
}

type Address {
  Loopback
}

type Socket

@external(erlang, "gen_tcp", "listen")
fn listen(port: Int, options: List(ListenOption)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "port")
fn socket_port(socket: Socket) -> Result(Int, Dynamic)

@external(erlang, "gen_tcp", "close")
fn close_socket(socket: Socket) -> Dynamic

@external(erlang, "inet", "format_error")
fn format_inet_error(reason: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> Atom

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String, modes: List(Atom)) -> Dynamic

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "json", "decode")
fn json_decode(bytes: BitArray) -> Dynamic

@external(erlang, "maps", "remove")
fn map_remove(key: String, map: Dynamic) -> Dynamic

@external(erlang, "erlang", "atom_to_binary")
fn atom_to_binary(reason: Dynamic) -> String

@external(erlang, "os", "getpid")
fn getpid() -> Charlist

@external(erlang, "erlang", "put")
fn put(key: Atom, value: a) -> Dynamic

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

@external(erlang, "init", "stop")
fn init_stop() -> Nil

@external(erlang, "supervisor", "terminate_child")
fn terminate_child(supervisor: Atom, child: Atom) -> Dynamic

@external(erlang, "logger", "get_handler_config")
fn handler_config() -> List(Dynamic)

@external(erlang, "logger_std_h", "filesync")
fn filesync(id: Dynamic) -> Dynamic
