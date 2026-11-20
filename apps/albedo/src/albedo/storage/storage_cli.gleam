//// Standalone storage helpers. Never initialize or migrate application storage.

import albedo/kernel/cell_storage
import albedo/lifecycle/server
import albedo/workspace/disk
import albedo_sdk/store
import albedo_sqlite
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// What identifies a file's contents between two reads: its device, inode,
/// size, and POSIX modification time.
pub opaque type FileIdentity {
  FileIdentity(device: Int, inode: Int, size: Int, modified: Int)
}

/// The command line's plain arguments.
pub fn arguments() -> List(String) {
  list.map(get_plain_arguments(), characters_to_binary)
}

/// The identity of the regular file at `path`, without following a final
/// symbolic link, or `None` when nothing is there.
fn identity(path: String) -> Result(Option(FileIdentity), String) {
  case disk.link_info(path) {
    Ok(disk.LinkInfo(disk.Regular, size, modified, device, inode)) ->
      Ok(Some(FileIdentity(device, inode, size, modified)))
    Ok(_) -> Error("expected a regular file: " <> path)
    Error("enoent") -> Ok(None)
    Error(reason) -> Error(reason <> ": " <> path)
  }
}

fn bytes(identity: FileIdentity) -> Int {
  identity.size
}

fn copy(source: String, destination: String) -> Result(Nil, String) {
  case copy_file(source, destination) {
    Ok(_) -> Ok(Nil)
    Error(reason) -> failure(source, reason)
  }
}

pub fn remove(path: String) -> Result(Nil, String) {
  case error_reason(delete_file(path)) {
    Ok(reason) -> failure(path, reason)
    Error(Nil) -> Ok(Nil)
  }
}

/// The reason of an `{error, Reason}` answer.
fn error_reason(answer: Dynamic) -> Result(Dynamic, Nil) {
  let decoder = {
    use tag <- decode.field(0, atom.decoder())
    use reason <- decode.field(1, decode.dynamic)
    case tag == atom.create("error") {
      True -> decode.success(reason)
      False -> decode.failure(reason, "error")
    }
  }
  case is_tuple(answer) {
    True -> decode.run(answer, decoder) |> result.replace_error(Nil)
    False -> Error(Nil)
  }
}

/// `"<reason>: <path>"`, such as `"eacces: /home/me/.albedo/albedo.db"`.
fn failure(path: String, reason: Dynamic) -> Result(a, String) {
  Error(reason_name(reason) <> ": " <> path)
}

fn reason_name(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> string.inspect(reason)
  }
}

fn lock_path(database: String) -> String {
  join_path(dirname(database), "daemon.lock")
}

fn database_uri(path: String, mode: String) -> String {
  let encoded = quote(absname(path), charlist.from_string("/"))
  "file:" <> encoded <> "?mode=" <> mode
}

/// One line from standard input, `None` at its end.
fn read_line() -> Result(Option(String), String) {
  let line = get_line("")
  case line == atom.to_dynamic(atom.create("eof")), error_reason(line) {
    True, _ -> Ok(None)
    False, Ok(reason) -> Error(reason_name(reason))
    False, Error(Nil) -> Ok(Some(characters_to_binary(line)))
  }
}

/// Halt when the owner closes standard input. Start this only after both
/// protocol lines have been consumed. Halting the VM stops SQLite work as well
/// as BEAM processes and releases the home lock.
fn watch_owner() -> Nil {
  let _ = process.spawn_unlinked(drain_owner)
  Nil
}

fn drain_owner() -> Nil {
  let chars = get_chars("", 4096)
  case
    chars == atom.to_dynamic(atom.create("eof"))
    || result.is_ok(error_reason(chars))
  {
    True -> halt(1)
    False -> drain_owner()
  }
}

@external(erlang, "erlang", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "init", "get_plain_arguments")
fn get_plain_arguments() -> List(Dynamic)

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "file", "copy")
fn copy_file(source: String, destination: String) -> Result(Int, Dynamic)

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "filename", "join")
fn join_path(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "uri_string", "quote")
fn quote(text: String, safe: charlist.Charlist) -> String

@external(erlang, "io", "get_line")
fn get_line(prompt: String) -> Dynamic

@external(erlang, "io", "get_chars")
fn get_chars(prompt: String, count: Int) -> Dynamic

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

type SessionBytes {
  SessionBytes(id: String, bytes: Int)
}

type Authorization {
  Authorization(apply: Bool, vacuum: Bool, before: Int, free_pages: Int)
}

pub fn main(arguments: List(String)) -> Nil {
  let outcome = case arguments {
    ["storage", "inspect", database, scratch] ->
      inspect(database, scratch, False)
    ["storage", "inspect-owned", database, scratch] ->
      inspect(database, scratch, True)
    ["storage", "maintain", home] -> maintain(home, remove, vacuum)
    _ ->
      Error(
        "usage: albedo-daemon storage inspect <database> <scratch-directory> | storage maintain <home>",
      )
  }
  finish(outcome)
}

pub fn finish(outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(_) -> halt(0)
    Error(error) -> {
      io.println_error(error)
      halt(1)
    }
  }
}

fn required_identity(path: String) -> Result(FileIdentity, String) {
  use found <- result.try(identity(path))
  case found {
    Some(value) -> Ok(value)
    None -> Error("file disappeared: " <> path)
  }
}

fn inspect(path: String, scratch: String, owned: Bool) -> Result(Nil, String) {
  let lock = lock_path(path)
  use found <- result.try(case owned {
    True -> Ok(None)
    False -> identity(lock)
  })
  use report <- result.try(case found {
    None -> copy_snapshot(path, scratch)
    Some(_) ->
      with_database(lock, "ro", fn(connection) {
        // A shared home lock excludes startup without changing the lock file.
        case
          sqlight.exec(
            "PRAGMA busy_timeout=0; BEGIN; SELECT name FROM sqlite_master",
            connection,
          )
        {
          Ok(_) -> copy_snapshot(path, scratch)
          Error(sqlight.SqlightError(code: sqlight.Busy, ..))
          | Error(sqlight.SqlightError(code: sqlight.Locked, ..)) ->
            read_snapshot(path)
          Error(error) -> Error(error.message)
        }
      })
  })
  io.println(json.to_string(report))
  Ok(Nil)
}

fn read_snapshot(path: String) -> Result(json.Json, String) {
  with_database(path, "ro", fn(connection) {
    use _ <- result.try(store.exec(connection, "PRAGMA query_only=ON; BEGIN"))
    // Closing the connection ends this read transaction, including on failure.
    projection(connection)
  })
}

fn copy_snapshot(path: String, scratch: String) -> Result(json.Json, String) {
  snapshot_with(path, scratch, copy)
}

/// The offline report of the database at `path`, read from a copy of it and
/// its WAL in `scratch`, or an error when the files changed while `copy`
/// copied them. A file's identity alone cannot tell: its time has one-second
/// precision, a checkpoint rewrites the database in place, and a restarted
/// WAL is rewritten from its start at the same size. So each live file must
/// also still hold exactly the bytes copied from it, read again after both
/// copies; the live files are only read, never opened with SQLite, which
/// would create `-shm` in the inspected home. A test passes a copy that lets
/// a writer act between files.
pub fn snapshot_with(
  path: String,
  scratch: String,
  copy: fn(String, String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  copy_files(path, scratch, copy)
}

fn copy_files(
  path: String,
  scratch: String,
  copy: fn(String, String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  let sources = [path, path <> "-wal"]
  use before <- result.try(list.try_map(sources, identity))
  use _ <- result.try(case before {
    [None, ..] ->
      Error("database disappeared before offline inspection; retry the report")
    _ -> Ok(Nil)
  })
  let snapshot = scratch <> "/albedo.sqlite"
  use _ <- result.try(
    list.zip(list.zip(sources, before), [snapshot, snapshot <> "-wal"])
    |> list.try_each(fn(entry) {
      let #(#(source, found), target) = entry
      case found {
        None -> Ok(Nil)
        Some(_) -> copy(source, target)
      }
    }),
  )
  use after <- result.try(list.try_map(sources, identity))
  use unchanged <- result.try(
    list.zip(list.zip(sources, before), [snapshot, snapshot <> "-wal"])
    |> list.try_fold(before == after, fn(unchanged, entry) {
      let #(#(source, found), target) = entry
      case unchanged, found {
        False, _ | _, None -> Ok(unchanged)
        True, Some(_) -> same_bytes(source, target)
      }
    }),
  )
  use _ <- result.try(case unchanged {
    True -> Ok(Nil)
    False ->
      Error(
        "storage changed while copying the offline snapshot; retry the report or query the running daemon",
      )
  })
  read_snapshot(snapshot)
}

/// Whether the files at `a` and `b` hold the same bytes, read a mebibyte at
/// a time.
fn same_bytes(a: String, b: String) -> Result(Bool, String) {
  use left <- result.try(
    open_raw(a) |> result.replace_error("cannot read " <> a),
  )
  let outcome = case open_raw(b) {
    Error(_) -> Error("cannot read " <> b)
    Ok(right) -> {
      let same = compare_chunks(left, right)
      let _ = close_raw(right)
      same
    }
  }
  let _ = close_raw(left)
  outcome
}

fn compare_chunks(left: Dynamic, right: Dynamic) -> Result(Bool, String) {
  case read_raw(left, 1_048_576), read_raw(right, 1_048_576) {
    Ok(Some(x)), Ok(Some(y)) if x == y -> compare_chunks(left, right)
    Ok(None), Ok(None) -> Ok(True)
    Ok(_), Ok(_) -> Ok(False)
    Error(why), _ | _, Error(why) -> Error(why)
  }
}

/// One read of `size` bytes from a raw file: `None` at its end.
fn read_raw(file: Dynamic, size: Int) -> Result(Option(BitArray), String) {
  let read = file_read(file, size)
  case decode.run(read, decode.at([1], decode.bit_array)) {
    Ok(bytes) -> Ok(Some(bytes))
    Error(_) ->
      case read == atom.to_dynamic(atom.create("eof")) {
        True -> Ok(None)
        False -> Error("cannot read the offline snapshot's sources")
      }
  }
}

fn open_raw(path: String) -> Result(Dynamic, Nil) {
  decode.run(
    file_open(path, [
      atom.create("read"),
      atom.create("raw"),
      atom.create("binary"),
    ]),
    decode.at([1], decode.dynamic),
  )
  |> result.replace_error(Nil)
}

@external(erlang, "file", "open")
fn file_open(path: String, modes: List(atom.Atom)) -> Dynamic

@external(erlang, "file", "read")
fn file_read(file: Dynamic, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close_raw(file: Dynamic) -> Dynamic

fn with_database(
  path: String,
  mode: String,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  use connection <- result.try(
    sqlight.open(database_uri(path, mode))
    |> result.map_error(fn(error) {
      case error.message {
        "" -> "could not open SQLite database: " <> path
        message -> message
      }
    }),
  )
  let outcome = run(connection)
  let _ = albedo_sqlite.close(connection)
  outcome
}

fn columns(
  connection: sqlight.Connection,
  table: String,
  required: List(String),
) -> Result(List(String), String) {
  use found <- result.try(
    store.rows(connection, "PRAGMA table_info(" <> table <> ")", [], {
      use name <- decode.field(1, decode.string)
      decode.success(name)
    }),
  )
  let missing = list.filter(required, fn(name) { !list.contains(found, name) })
  case missing {
    [] -> Ok(found)
    _ ->
      Error(
        "unsupported storage layout: "
        <> table
        <> " lacks "
        <> string.join(missing, ", ")
        <> "; use a compatible daemon to inspect or upgrade this database",
      )
  }
}

/// The offline report's database half, read on `connection`.
pub fn projection(connection: sqlight.Connection) -> Result(json.Json, String) {
  use tables <- result.try(
    store.rows(
      connection,
      "SELECT name FROM sqlite_master WHERE type='table'",
      [],
      {
        use name <- decode.field(0, decode.string)
        decode.success(name)
      },
    ),
  )
  use session_columns <- result.try(columns(connection, "sessions", ["id"]))
  use _ <- result.try(columns(connection, "transcript", ["session", "payload"]))
  // Older layouts kept the pinned prompt on the session row.
  let pinned = case list.contains(session_columns, "pinned_context") {
    True -> "COALESCE(octet_length(pinned_context),0)"
    False -> "0"
  }
  use sessions <- result.try(
    store.rows(
      connection,
      "SELECT id," <> pinned <> " FROM sessions ORDER BY id",
      [],
      {
        use id <- decode.field(0, decode.string)
        use bytes <- decode.field(1, decode.int)
        decode.success(SessionBytes(id, bytes))
      },
    )
    |> result.map_error(fn(_) {
      "unsupported storage layout: invalid session identity; use a compatible daemon to inspect this database"
    }),
  )
  let identities = list.map(sessions, fn(session) { session.id })
  use _ <- result.try(case list.any(identities, fn(id) { id == "" }) {
    True ->
      Error(
        "unsupported storage layout: invalid session identity; use a compatible daemon to inspect this database",
      )
    False -> Ok(Nil)
  })
  use _ <- result.try(
    case list.length(list.unique(identities)) == list.length(identities) {
      True -> Ok(Nil)
      False ->
        Error(
          "unsupported storage layout: duplicate session identities; use a compatible daemon to inspect this database",
        )
    },
  )
  use sessions <- result.try(add_sizes(
    connection,
    sessions,
    "SELECT session,COALESCE(sum(octet_length(payload)),0) FROM transcript GROUP BY session",
  ))
  use sessions <- result.try(case list.contains(tables, "session_prompts") {
    False -> Ok(sessions)
    True -> {
      use _ <- result.try(
        columns(connection, "session_prompts", ["session", "kind", "context"]),
      )
      add_sizes(
        connection,
        sessions,
        "SELECT session,COALESCE(sum(octet_length(context)),0) FROM session_prompts WHERE kind='pinned' GROUP BY session",
      )
    }
  })
  use sessions <- result.try(case list.contains(tables, "transcript_traces") {
    False -> Ok(sessions)
    True -> {
      use _ <- result.try(
        columns(connection, "transcript_traces", [
          "session",
          "cell_id",
          "payload",
        ]),
      )
      add_sizes(
        connection,
        sessions,
        "SELECT session,COALESCE(sum(octet_length(payload)),0) FROM transcript_traces GROUP BY session",
      )
    }
  })
  use _ <- result.try(case list.contains(tables, "cell_traces") {
    False -> Ok([])
    True -> columns(connection, "cell_traces", ["id", "payload"])
  })
  use sessions <- result.try(case list.contains(tables, "cells") {
    False -> Ok(sessions)
    True -> {
      use _ <- result.try(
        columns(connection, "cells", ["id", "session", "source", "payload"]),
      )
      add_sizes(
        connection,
        sessions,
        cell_storage.bytes_by_session_query(traces: list.contains(
          tables,
          "cell_traces",
        )),
      )
    }
  })
  use images <- result.try(case list.contains(tables, "images") {
    False -> Ok(0)
    True -> {
      use _ <- result.try(columns(connection, "images", ["data"]))
      scalar(
        connection,
        "SELECT COALESCE(sum(octet_length(data)),0) FROM images",
      )
    }
  })
  use free_pages <- result.try(scalar(connection, "PRAGMA freelist_count"))
  use page_size <- result.try(scalar(connection, "PRAGMA page_size"))
  Ok(
    json.object([
      #(
        "sessions",
        json.array(sessions, fn(session) {
          json.object([
            #("id", json.string(session.id)),
            #("bytes", json.int(session.bytes)),
          ])
        }),
      ),
      #("images", json.int(images)),
      #("free_pages", json.int(free_pages)),
      #("page_size", json.int(page_size)),
    ]),
  )
}

fn add_sizes(
  connection: sqlight.Connection,
  sessions: List(SessionBytes),
  sql: String,
) -> Result(List(SessionBytes), String) {
  use sizes <- result.try(
    store.rows(connection, sql, [], {
      use id <- decode.field(0, decode.optional(decode.string))
      use bytes <- decode.field(1, decode.int)
      decode.success(#(id, bytes))
    }),
  )
  let sizes = dict.from_list(sizes)
  Ok(
    list.map(sessions, fn(session) {
      SessionBytes(
        ..session,
        bytes: session.bytes
          + result.unwrap(dict.get(sizes, Some(session.id)), 0),
      )
    }),
  )
}

fn scalar(connection: sqlight.Connection, sql: String) -> Result(Int, String) {
  store.one(
    connection,
    sql,
    [],
    {
      use value <- decode.field(0, decode.int)
      decode.success(value)
    },
    "missing storage accounting value",
  )
}

pub fn vacuum(path: String) -> Result(Nil, String) {
  with_database(path, "rw", store.exec(_, "VACUUM"))
}

/// The caller owns the home lock for this whole handshake. Effect callbacks
/// let lifetime tests pause actual work without production environment hooks.
pub fn maintain(
  home: String,
  remove_file: fn(String) -> Result(Nil, String),
  vacuum_database: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  use _ <- result.try(
    server.claim_home(home)
    |> result.map_error(fn(error) {
      case error.code {
        sqlight.Busy | sqlight.Locked ->
          "storage is in use by an Albedo daemon or maintenance command; stop Albedo after its work finishes, or wait for maintenance, then try again; no files have been removed"
        _ ->
          case error.message {
            "" -> "could not claim storage: " <> home
            message -> message
          }
      }
    }),
  )
  use line <- result.try(read_line())
  use paths <- result.try(case line {
    None -> Error("missing maintenance candidates")
    Some(line) ->
      json.parse(line, {
        use paths <- decode.field("paths", decode.list(decode.string))
        decode.success(paths)
      })
      |> result.replace_error("invalid maintenance candidates")
  })
  use captured <- result.try(list.try_map(paths, required_identity))
  io.println("{\"ready\":true}")
  use line <- result.try(read_line())
  case line {
    None -> Ok(Nil)
    Some(line) -> {
      use work <- result.try(
        json.parse(line, {
          use apply <- decode.field("apply", decode.bool)
          use vacuum <- decode.field("vacuum", decode.bool)
          use before <- decode.field("before", decode.int)
          use free_pages <- decode.field("free_pages", decode.int)
          decode.success(Authorization(apply, vacuum, before, free_pages))
        })
        |> result.replace_error("invalid maintenance authorization"),
      )
      case work.apply {
        False -> Ok(Nil)
        True -> {
          watch_owner()
          use _ <- result.try(
            list.zip(paths, captured)
            |> list.try_each(fn(entry) {
              let #(path, approved) = entry
              use fresh <- result.try(required_identity(path))
              case fresh == approved {
                True -> Ok(Nil)
                False ->
                  Error(
                    "file changed after the preview; cleanup stopped: " <> path,
                  )
              }
            }),
          )
          use _ <- result.try(list.try_each(paths, remove_file))
          use report <- result.try(shrink(home, work, vacuum_database))
          io.println(json.to_string(json.object([#("result", report)])))
          Ok(Nil)
        }
      }
    }
  }
}

fn shrink(
  home: String,
  work: Authorization,
  vacuum_database: fn(String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  let path = home <> "/albedo.sqlite"
  use after <- result.try(case work.vacuum {
    False -> Ok(0)
    True if work.before == 0 -> Error("no SQLite database to shrink")
    True if work.free_pages == 0 -> Ok(0)
    True -> {
      use _ <- result.try(vacuum_database(path))
      use found <- result.try(required_identity(path))
      Ok(bytes(found))
    }
  })
  let vacuumed = work.vacuum && work.free_pages != 0
  Ok(
    json.object([
      #("VacuumSkipped", json.bool(work.vacuum && work.free_pages == 0)),
      #("Vacuumed", json.bool(vacuumed)),
      #(
        "Before",
        json.int(case vacuumed {
          True -> work.before
          False -> 0
        }),
      ),
      #("After", json.int(after)),
    ]),
  )
}
