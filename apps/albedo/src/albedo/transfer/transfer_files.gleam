//// Transfer staging on disk: bounded copies, digests, resumable appends, free
//// space, the home's identity, and one worker per transfer.
////
//// Errors name the path and the posix reason, as in `"/path: enoent"`.

import albedo_bytes/digest
import albedo_bytes/term
import albedo_file/info
import albedo_ports
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const chunk = 524_288

type Device

/// `file:open` modes, spelled as the atoms they encode.
type Mode {
  Read
  Write
  Exclusive
  Raw
  Binary
}

/// What `file:read` answered.
type Chunk {
  Bytes(BitArray)
  Eof
  Failed(Dynamic)
}

/// The names of the regular files directly in `directory`, sorted. A missing
/// directory has none.
pub fn regular_files(directory: String) -> Result(List(String), String) {
  case info.read_link(directory) {
    Error(info.Missing) -> Ok([])
    Error(error) ->
      Error(directory <> ": " <> atom.to_string(info.reason(error)))
    Ok(info.Info(kind: info.Directory, ..)) ->
      info.list(directory)
      |> result.map_error(fn(error) {
        directory <> ": " <> atom.to_string(info.reason(error))
      })
      |> result.map(fn(names) {
        names
        |> list.filter(fn(name) { is_regular(join(directory, name)) })
        |> term.sort
      })
    Ok(_) -> Error(directory <> " is not a directory")
  }
}

/// Whether `path` itself is a regular file. A symbolic link is not.
pub fn is_regular(path: String) -> Bool {
  case info.read_link(path) {
    Ok(info.Info(kind: info.Regular, ..)) -> True
    _ -> False
  }
}

/// Copy `source` to a new private file `target`, hashing as it goes, and
/// answer its size and SHA-256. A copy past `max_bytes` fails and removes
/// `target`.
pub fn copy_file(
  source: String,
  target: String,
  max_bytes: Int,
) -> Result(#(Int, String), String) {
  case open(source, [Read, Raw, Binary]) {
    Error(reason) -> Error(reason_text(source, reason))
    Ok(input) -> {
      let copied = case open(target, [Write, Exclusive, Raw, Binary]) {
        Error(reason) -> Ok(Error(reason_text(target, reason)))
        Ok(output) -> {
          let copied = case is_ok(change_mode(target, 0o600)) {
            True ->
              copy(
                input,
                output,
                crypto.new_hasher(crypto.Sha256),
                0,
                max_bytes,
              )
            False -> Error(Nil)
          }
          let _ = close(output)
          case copied {
            Ok(Error(_)) -> {
              let _ = delete(target)
              copied
            }
            _ -> copied
          }
        }
      }
      let _ = close(input)
      // A mode or sync failure raises after both files close.
      let assert Ok(result) = copied as "transfer copy failed"
      result
    }
  }
}

/// The copy's answer, or `Error(Nil)` when the target could not be synced.
fn copy(
  input: Device,
  output: Device,
  hasher: crypto.Hasher,
  bytes: Int,
  max: Int,
) -> Result(Result(#(Int, String), String), Nil) {
  case read(input) {
    Eof ->
      case is_ok(sync(output)) {
        True -> Ok(Ok(#(bytes, digest.hex(crypto.digest(hasher)))))
        False -> Error(Nil)
      }
    Bytes(data) ->
      case bytes + bit_array.byte_size(data) > max {
        True -> Ok(Error("file is larger than its transfer allows"))
        False -> {
          let written = write(output, data)
          case is_ok(written) {
            True ->
              copy(
                input,
                output,
                crypto.hash_chunk(hasher, data),
                bytes + bit_array.byte_size(data),
                max,
              )
            False ->
              Ok(Error(reason_text("transfer file", error_reason(written))))
          }
        }
      }
    Failed(reason) -> Ok(Error(reason_text("transfer file", reason)))
  }
}

/// Write `bytes` to a new private file `target`, synced, and answer its size
/// and SHA-256.
pub fn write_file(
  target: String,
  bytes: BitArray,
) -> Result(#(Int, String), String) {
  case open(target, [Write, Exclusive, Raw, Binary]) {
    Error(reason) -> Error(reason_text(target, reason))
    Ok(output) -> {
      let written =
        is_ok(change_mode(target, 0o600))
        && is_ok(write(output, bytes))
        && is_ok(sync(output))
      let _ = close(output)
      let assert True = written as "transfer file not written"
      Ok(#(
        bit_array.byte_size(bytes),
        digest.hex(crypto.hash(crypto.Sha256, bytes)),
      ))
    }
  }
}

/// The SHA-256 of the file at `path`, in lowercase hex.
pub fn digest(path: String) -> Result(String, String) {
  case open(path, [Read, Raw, Binary]) {
    Error(reason) -> Error(reason_text(path, reason))
    Ok(input) -> {
      let hashed = hash(input, crypto.new_hasher(crypto.Sha256))
      let _ = close(input)
      let assert Ok(digest) = hashed as "transfer file not readable"
      Ok(digest)
    }
  }
}

fn hash(input: Device, hasher: crypto.Hasher) -> Result(String, Nil) {
  case read(input) {
    Eof -> Ok(digest.hex(crypto.digest(hasher)))
    Bytes(data) -> hash(input, crypto.hash_chunk(hasher, data))
    Failed(_) -> Error(Nil)
  }
}

/// Write `bytes` at `offset` of a partial file no longer than `limit`, and
/// answer the file's new length. A repeat of bytes already there is accepted.
/// A gap or different bytes are not.
pub fn append_at(
  path: String,
  offset: Int,
  bytes: BitArray,
  limit: Int,
) -> Result(Int, String) {
  let size = case read_file_info(path) {
    Ok(info) -> info_size(info)
    Error(reason) -> {
      let assert True = reason == enoent() as "partial file not readable"
      0
    }
  }
  let length = bit_array.byte_size(bytes)
  let end = offset + length
  case offset < 0, end > limit, offset > size {
    True, _, _ -> Error("offset is negative")
    _, True, _ -> Error("chunk runs past the segment's length")
    _, _, True -> Error("chunk leaves a gap; resume at " <> int.to_string(size))
    _, _, _ -> {
      let overlap = int.min(size - offset, length)
      use _ <- result.try(check_overlap(path, offset, bytes, overlap))
      use <- bool.guard(end <= size, Ok(size))
      let assert Ok(suffix) = bit_array.slice(bytes, overlap, length - overlap)
      let assert Ok(output) = open(path, [Read, Write, Raw, Binary])
        as "partial file not writable"
      case size == 0 {
        True -> {
          let _ = change_mode(path, 0o600)
          Nil
        }
        False -> Nil
      }
      let stored =
        is_ok(pwrite(output, size, suffix)) && is_ok(datasync(output))
      let _ = close(output)
      let assert True = stored as "partial file not written"
      Ok(end)
    }
  }
}

fn check_overlap(
  path: String,
  offset: Int,
  bytes: BitArray,
  overlap: Int,
) -> Result(Nil, String) {
  use <- bool.guard(overlap == 0, Ok(Nil))
  let assert Ok(prefix) = bit_array.slice(bytes, 0, overlap)
  let assert Ok(input) = open(path, [Read, Raw, Binary])
    as "partial file not readable"
  let held = pread(input, offset, overlap)
  let _ = close(input)
  case decode.run(held, ok_bytes()) {
    Ok(found) if found == prefix -> Ok(Nil)
    _ -> Error("chunk differs from bytes already received")
  }
}

/// The size of the file at `path`, or 0 when it cannot be read.
pub fn file_size(path: String) -> Int {
  case read_file_info(path) {
    Ok(info) -> info_size(info)
    Error(_) -> 0
  }
}

/// Free bytes on the filesystem holding `path`, from df's POSIX output.
pub fn free_bytes(path: String) -> Result(Int, String) {
  case albedo_ports.find_executable("df") {
    Error(Nil) -> Error("df is not on PATH")
    Ok(df) -> {
      let port =
        albedo_ports.open(df, [
          albedo_ports.Args(["-Pk", path]),
          albedo_ports.ExitStatus,
          albedo_ports.Binary,
          albedo_ports.StderrToStdout,
        ])
      case albedo_ports.collect(port, 10_000) {
        Ok(#(0, output)) -> free_line(output)
        Ok(#(_, output)) -> Error(string.trim(bytes_text(output)))
        Error(Nil) -> Error("df did not answer")
      }
    }
  }
}

fn free_line(output: BitArray) -> Result(Int, String) {
  let lines =
    split_bytes(output, <<"\n">>, [
      atom.create("global"),
      atom.create("trim_all"),
    ])
  case lines {
    [_, line, ..] ->
      case lexemes(line, charlist.from_string(" ")) {
        [_, _, _, available, ..] -> {
          let assert Ok(kibibytes) = int.parse(available)
            as "df answered a non-numeric size"
          Ok(kibibytes * 1024)
        }
        _ -> Error("df answered an unexpected line")
      }
    _ -> Error("df answered nothing")
  }
}

/// This home's durable identity, made once. Two first callers at once each
/// write their own candidate and link it into place. The one that loses reads
/// the winner's.
pub fn identity(home: String) -> Result(String, String) {
  let path = join(home, "identity")
  case read_text(path) {
    Ok(id) -> Ok(string.trim(id))
    Error(reason) ->
      case reason == enoent() {
        False -> Error(reason_text(path, reason))
        True -> {
          let id = digest.hex(crypto.strong_random_bytes(16))
          let partial = path <> "." <> id
          let assert True =
            is_ok(write_synced(partial, id, [atom.create("sync")]))
            as "identity candidate not written"
          let linked = make_link(partial, path)
          let _ = delete(partial)
          case is_ok(linked) {
            True -> Ok(id)
            False ->
              case error_reason(linked) == eexist() {
                True -> identity(home)
                False -> Error(reason_text(path, error_reason(linked)))
              }
          }
        }
      }
  }
}

/// Remove `path` and everything below it. A missing path is already removed.
pub fn remove_tree(path: String) -> Result(Nil, String) {
  let removed = del_dir_r(path)
  case is_ok(removed) || error_reason(removed) == enoent() {
    True -> Ok(Nil)
    False -> Error(reason_text(path, error_reason(removed)))
  }
}

/// Make `path` and its parents. Staging holds session rows and secrets, so
/// every directory up to `transfers` is made private to the owner.
pub fn ensure_dir(path: String) -> Result(Nil, String) {
  let made = ensure_path(path)
  case is_ok(made) {
    True -> {
      private_dirs(path)
      Ok(Nil)
    }
    False -> Error(reason_text(path, error_reason(made)))
  }
}

fn private_dirs(path: String) -> Nil {
  let parent = dirname(path)
  let assert True = is_ok(change_mode(path, 0o700))
    as "staging directory mode not set"
  case basename(path) == "transfers" || parent == path {
    True -> Nil
    False -> private_dirs(parent)
  }
}

/// Make the file at `path` readable and writable by its owner alone.
pub fn private(path: String) -> Result(Nil, String) {
  let changed = change_mode(path, 0o600)
  case is_ok(changed) {
    True -> Ok(Nil)
    False -> Error(reason_text(path, error_reason(changed)))
  }
}

/// Rename `from` to `to`.
pub fn rename(from: String, to: String) -> Result(Nil, String) {
  let renamed = rename_file(from, to)
  case is_ok(renamed) {
    True -> Ok(Nil)
    False -> Error(reason_text(from, error_reason(renamed)))
  }
}

/// Copy `from` to `to` through a temporary name, unless `to` already exists.
/// An install that resumes after a crash repeats nothing it finished.
pub fn install_file(from: String, to: String) -> Result(Nil, String) {
  case is_regular(to) {
    True -> Ok(Nil)
    False -> {
      let partial = to <> ".part"
      let _ = delete(partial)
      let parents = ensure_parent(to)
      case is_ok(parents) {
        True ->
          copy_file(from, partial, 9_223_372_036_854_775_807)
          |> result.try(fn(_) { rename(partial, to) })
        False -> Error(reason_text(to, error_reason(parents)))
      }
    }
  }
}

// ---- one worker per transfer -------------------------------------------------

/// The global name `{albedo_transfer, Key}` a running worker holds.
type WorkerName {
  AlbedoTransfer(key: String)
}

/// The messages of the worker protocol, as `{Tag, Pid}` records.
type Signal {
  Go(Pid)
  Stop(Pid)
  Wake(Pid)
  Acked(Pid)
}

/// Run `work` in a new process unless one already runs for `key`, and answer
/// whether this call started it. A call that finds one running wakes it, and
/// the worker runs `work` again once it returns, so a wake that lands after
/// the worker's last read is not lost. The worker leaves the name before it
/// looks for wakes. A wake it never saw, because it exited between the
/// caller's look-up and send, is run again by the caller's watcher.
pub fn run_once(key: String, work: fn() -> Nil) -> Bool {
  let parent = process.self()
  let pid =
    process.spawn_unlinked(fn() {
      let start =
        process.new_selector()
        |> process.select_record(atom.create("go"), 1, fn(_) { True })
        |> process.select_record(atom.create("stop"), 1, fn(_) { False })
      case process.selector_receive_forever(start) {
        True -> worker(key, work)
        False -> Nil
      }
    })
  case register_name(AlbedoTransfer(key), pid) == atom.create("yes") {
    True -> {
      send(pid, Go(parent))
      True
    }
    False -> {
      send(pid, Stop(parent))
      wake(key, work)
      False
    }
  }
}

fn worker(key: String, work: fn() -> Nil) -> Nil {
  work()
  let _ = unregister_name(AlbedoTransfer(key))
  case collect_wakes([]) {
    [] -> Nil
    wakers -> {
      let again = register_name(AlbedoTransfer(key), process.self())
      list.each(wakers, fn(waker) { send(waker, Acked(process.self())) })
      case again == atom.create("yes") {
        True -> worker(key, work)
        False -> Nil
      }
    }
  }
}

fn collect_wakes(wakers: List(Pid)) -> List(Pid) {
  let wakes =
    process.new_selector()
    |> process.select_record(atom.create("wake"), 1, signal_pid)
  case process.selector_receive(wakes, 0) {
    Ok(Ok(waker)) -> collect_wakes([waker, ..wakers])
    Ok(Error(Nil)) -> collect_wakes(wakers)
    Error(Nil) -> wakers
  }
}

fn wake(key: String, work: fn() -> Nil) -> Nil {
  process.spawn_unlinked(fn() {
    case whereis_name(AlbedoTransfer(key)) |> decode.run(pid_decoder()) {
      Error(_) -> {
        let _ = run_once(key, work)
        Nil
      }
      Ok(running) -> {
        let monitor = process.monitor(running)
        send(running, Wake(process.self()))
        await_ack(key, work, running, monitor)
      }
    }
  })
  Nil
}

fn await_ack(
  key: String,
  work: fn() -> Nil,
  running: Pid,
  monitor: process.Monitor,
) -> Nil {
  let outcome =
    process.new_selector()
    |> process.select_record(atom.create("acked"), 1, fn(message) {
      case signal_pid(message) == Ok(running) {
        True -> AckedByWorker
        False -> AckedByOther
      }
    })
    |> process.select_specific_monitor(monitor, fn(_) { WorkerDown })
  case process.selector_receive_forever(outcome) {
    AckedByWorker -> process.demonitor_process(monitor)
    AckedByOther -> await_ack(key, work, running, monitor)
    WorkerDown -> {
      let _ = run_once(key, work)
      Nil
    }
  }
}

type AckOutcome {
  AckedByWorker
  AckedByOther
  WorkerDown
}

fn signal_pid(message: Dynamic) -> Result(Pid, Nil) {
  decode.run(message, decode.at([1], pid_decoder()))
  |> result.replace_error(Nil)
}

fn pid_decoder() -> decode.Decoder(Pid) {
  decode.new_primitive_decoder("Pid", fn(value) {
    case is_pid(value) {
      True -> Ok(unsafe_pid(value))
      False -> Error(process.self())
    }
  })
}

// ---- helpers -------------------------------------------------------------------

fn reason_text(path: String, reason: Dynamic) -> String {
  path <> ": " <> atom_to_binary(reason)
}

fn is_ok(answer: Dynamic) -> Bool {
  answer == atom.to_dynamic(atom.create("ok"))
}

/// `Reason` of `{error, Reason}`.
fn error_reason(answer: Dynamic) -> Dynamic {
  decode.run(answer, decode.at([1], decode.dynamic))
  |> result.unwrap(answer)
}

fn enoent() -> Dynamic {
  atom.to_dynamic(atom.create("enoent"))
}

fn eexist() -> Dynamic {
  atom.to_dynamic(atom.create("eexist"))
}

fn read(device: Device) -> Chunk {
  let answer = read_device(device, chunk)
  case decode.run(answer, ok_bytes()) {
    Ok(bytes) -> Bytes(bytes)
    Error(_) ->
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Eof
        False -> Failed(error_reason(answer))
      }
  }
}

/// `{ok, Bytes}`.
fn ok_bytes() -> decode.Decoder(BitArray) {
  use tag <- decode.field(0, atom.decoder())
  use bytes <- decode.field(1, decode.bit_array)
  case atom.to_string(tag) {
    "ok" -> decode.success(bytes)
    _ -> decode.failure(bytes, "ok")
  }
}

/// Field 1 of OTP's `#file_info{}` record.
fn info_size(info: Dynamic) -> Int {
  let assert Ok(size) = decode.run(info, decode.at([1], decode.int))
    as "file_info without a size"
  size
}

fn bytes_text(bytes: BitArray) -> String {
  unsafe_text(bytes)
}

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filename", "basename")
fn basename(path: String) -> String

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic

@external(erlang, "file", "read")
fn read_device(device: Device, size: Int) -> Dynamic

@external(erlang, "file", "write")
fn write(device: Device, bytes: BitArray) -> Dynamic

@external(erlang, "file", "pread")
fn pread(device: Device, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "pwrite")
fn pwrite(device: Device, offset: Int, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync(device: Device) -> Dynamic

@external(erlang, "file", "datasync")
fn datasync(device: Device) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "read_file")
fn read_text(path: String) -> Result(String, Dynamic)

@external(erlang, "file", "write_file")
fn write_synced(path: String, text: String, modes: List(Atom)) -> Dynamic

@external(erlang, "file", "make_link")
fn make_link(existing: String, new: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "rename")
fn rename_file(from: String, to: String) -> Dynamic

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_dir")
fn ensure_parent(path: String) -> Dynamic

@external(erlang, "erlang", "atom_to_binary")
fn atom_to_binary(reason: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_text(bytes: BitArray) -> String

@external(erlang, "binary", "split")
fn split_bytes(
  bytes: BitArray,
  pattern: BitArray,
  options: List(Atom),
) -> List(BitArray)

@external(erlang, "string", "lexemes")
fn lexemes(line: BitArray, separators: Charlist) -> List(String)

@external(erlang, "global", "register_name")
fn register_name(name: WorkerName, pid: Pid) -> Atom

@external(erlang, "global", "unregister_name")
fn unregister_name(name: WorkerName) -> Dynamic

@external(erlang, "global", "whereis_name")
fn whereis_name(name: WorkerName) -> Dynamic

@external(erlang, "erlang", "send")
fn send(pid: Pid, message: Signal) -> Signal

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> Pid
