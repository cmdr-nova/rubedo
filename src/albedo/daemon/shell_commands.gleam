//// Human shell commands are durable resources, independent of model tools/kernels.
//// The session actor serializes admission and transcript commitment. This owner
//// persists bounded sanitized output on the core writer, never whole job results.

import albedo/daemon/operations
import albedo/daemon/refusal.{type Refusal}
import albedo/daemon/shell_capture
import albedo/daemon/usage
import albedo/harness/kernel/environment
import albedo/harness/kernel/python_tree
import albedo/harness/sdk/input
import albedo/harness/sdk/letter
import albedo/harness/sdk/port_program
import albedo/harness/sdk/store
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub const output_limit = 16_777_216

pub const preview_limit = 65_536

const chunk_limit = 65_536

/// Where a human shell command stands. Only `Running` can still change.
pub type Status {
  Running
  Completed
  Cancelled
  Failed
  /// Its session stopped while it ran.
  Interrupted
}

/// The spelling of `status` in storage, on the wire and in the helper's frames.
pub fn status_name(status: Status) -> String {
  case status {
    Running -> "running"
    Completed -> "completed"
    Cancelled -> "cancelled"
    Failed -> "failed"
    Interrupted -> "interrupted"
  }
}

fn status_decoder() -> decode.Decoder(Status) {
  use name <- decode.then(decode.string)
  case name {
    "running" -> decode.success(Running)
    "completed" -> decode.success(Completed)
    "cancelled" -> decode.success(Cancelled)
    "interrupted" -> decode.success(Interrupted)
    "failed" -> decode.success(Failed)
    _ -> decode.failure(Failed, "shell command status")
  }
}

/// Whether the session's transcript or inbox has taken the command's result.
pub type Delivery {
  Pending
  Delivered
  /// A rewind cut the transcript row it was attached to.
  Detached
  Unknown
}

pub fn delivery_name(delivery: Delivery) -> String {
  case delivery {
    Pending -> "pending"
    Delivered -> "delivered"
    Detached -> "detached"
    Unknown -> "unknown"
  }
}

fn delivery_decoder() -> decode.Decoder(Delivery) {
  use name <- decode.then(decode.string)
  case name {
    "pending" -> decode.success(Pending)
    "delivered" -> decode.success(Delivered)
    "detached" -> decode.success(Detached)
    "unknown" -> decode.success(Unknown)
    _ -> decode.failure(Unknown, "shell command delivery")
  }
}

pub type Command {
  Command(
    id: String,
    command: String,
    status: Status,
    exit_code: Option(Int),
    output: String,
    output_bytes: Int,
    truncated: Bool,
    error: Option(String),
    history_seq: Option(Int),
    delivery: Delivery,
    model_text_bytes: Int,
  )
}

pub type Frame {
  Output(String, Bool)
  Ended(Status, Option(Int), Option(String))
}

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(store.exec(
    db,
    "CREATE TABLE IF NOT EXISTS shell_commands(session TEXT NOT NULL REFERENCES sessions(id),id TEXT NOT NULL,command TEXT NOT NULL,status TEXT NOT NULL,exit_code INTEGER,output TEXT NOT NULL DEFAULT '',output_bytes INTEGER NOT NULL DEFAULT 0,truncated INTEGER NOT NULL DEFAULT 0,error TEXT,history_seq INTEGER,delivery TEXT NOT NULL DEFAULT 'unknown',PRIMARY KEY(session,id)); CREATE INDEX IF NOT EXISTS shell_commands_pending ON shell_commands(session,history_seq); CREATE TABLE IF NOT EXISTS shell_command_output(session TEXT NOT NULL,id TEXT NOT NULL,offset INTEGER NOT NULL,content BLOB NOT NULL,PRIMARY KEY(session,id,offset),FOREIGN KEY(session,id) REFERENCES shell_commands(session,id) ON DELETE CASCADE);",
  ))
  use columns <- result.try(store.rows(
    db,
    "PRAGMA table_info(shell_commands)",
    [],
    decode.field(1, decode.string, decode.success),
  ))
  use _ <- result.try(case list.contains(columns, "delivery") {
    True -> Ok(Nil)
    False ->
      store.exec(
        db,
        "ALTER TABLE shell_commands ADD COLUMN delivery TEXT NOT NULL DEFAULT 'unknown'",
      )
  })
  use _ <- result.try(store.exec(
    db,
    "CREATE INDEX IF NOT EXISTS shell_commands_delivery ON shell_commands(session,delivery,history_seq)",
  ))
  use _ <- result.try(case capture_root(db) {
    Some(root) -> {
      use _ <- result.try(recover_captures(db, root))
      sweep_captures(db, root)
    }
    None -> Ok(Nil)
  })
  store.exec(
    db,
    "UPDATE shell_commands SET status='interrupted',error='daemon stopped before command completion' WHERE status='running'",
  )
}

/// A capture cut short by a crash keeps the prefix both its row and its file
/// hold, ending on a whole UTF-8 sequence, so pages read to a clean end.
fn recover_captures(
  db: sqlight.Connection,
  root: String,
) -> Result(Nil, String) {
  use running <- result.try(
    store.rows(
      db,
      "SELECT session,id,output,output_bytes FROM shell_commands WHERE status='running'",
      [],
      {
        use session <- decode.field(0, decode.string)
        use id <- decode.field(1, decode.string)
        use preview <- decode.field(2, decode.string)
        use bytes <- decode.field(3, decode.int)
        decode.success(#(session, id, preview, bytes))
      },
    ),
  )
  list.try_each(running, fn(row) {
    let #(session, id, preview, bytes) = row
    let path = capture_path(root, session, id)
    case file_size(path) {
      Error("missing") -> Ok(Nil)
      Error(error) -> Error(error)
      Ok(size) -> {
        use kept <- result.try(complete(path, int.min(size, bytes)))
        use _ <- result.try(case kept < size {
          True -> truncate(path, kept)
          False -> Ok(Nil)
        })
        store.run(
          db,
          "UPDATE shell_commands SET output=?,output_bytes=? WHERE session=? AND id=?",
          [
            sqlight.text(prefix(preview, kept)),
            sqlight.int(kept),
            sqlight.text(session),
            sqlight.text(id),
          ],
        )
      }
    }
  })
}

/// Removes capture files no row names: a crash between a session's deletion
/// and its files' removal, or a fork whose transaction did not commit.
fn sweep_captures(db: sqlight.Connection, root: String) -> Result(Nil, String) {
  use sessions <- result.try(entries(root))
  list.try_each(sessions, fn(session) {
    use names <- result.try(entries(root <> "/" <> session))
    use kept <- result.try(store.rows(
      db,
      "SELECT id FROM shell_commands WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    ))
    case kept {
      [] -> remove(root <> "/" <> session)
      _ ->
        list.try_each(names, fn(name) {
          case list.contains(kept, name) {
            True -> Ok(Nil)
            False -> remove(capture_path(root, session, name))
          }
        })
    }
  })
}

fn decoder(session: String) -> decode.Decoder(Command) {
  use id <- decode.field(0, decode.string)
  use command <- decode.field(1, decode.string)
  use status <- decode.field(2, status_decoder())
  use exit_code <- decode.field(3, decode.optional(decode.int))
  use output <- decode.field(4, decode.string)
  use output_bytes <- decode.field(5, decode.int)
  use truncated <- decode.field(6, decode.int)
  use error <- decode.field(7, decode.optional(decode.string))
  use history_seq <- decode.field(8, decode.optional(decode.int))
  use delivery <- decode.field(9, delivery_decoder())
  let command =
    Command(
      id,
      command,
      status,
      exit_code,
      output,
      output_bytes,
      truncated != 0,
      error,
      history_seq,
      delivery,
      0,
    )
  decode.success(
    Command(
      ..command,
      model_text_bytes: string.byte_size(model_text(session, command)),
    ),
  )
}

const columns =
  "id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery"

fn find_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Option(Command), String) {
  store.rows(
    db,
    "SELECT " <> columns <> " FROM shell_commands WHERE session=? AND id=?",
    [sqlight.text(session), sqlight.text(id)],
    decoder(session),
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

pub fn read_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Command, String) {
  store.one(
    db,
    "SELECT " <> columns <> " FROM shell_commands WHERE session=? AND id=?",
    [sqlight.text(session), sqlight.text(id)],
    decoder(session),
    "shell command not found",
  )
}

/// The command, or `ShellCommandNotFound` when the session has none by that id.
pub fn read(
  ledger: store.Store,
  session: String,
  id: String,
) -> Result(Command, Refusal) {
  use found <- result.try(
    store.snapshot(ledger, fn(db) {
      store.rows(
        db,
        "SELECT " <> columns <> " FROM shell_commands WHERE session=? AND id=?",
        [sqlight.text(session), sqlight.text(id)],
        decoder(session),
      )
    })
    |> refusal.storage,
  )
  case found {
    [command, ..] -> Ok(command)
    [] -> Error(refusal.ShellCommandNotFound)
  }
}

pub fn pending_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Command), String) {
  store.rows(
    db,
    "SELECT "
      <> columns
      <> " FROM shell_commands WHERE session=? AND history_seq IS NULL ORDER BY id LIMIT 32",
    [sqlight.text(session)],
    decoder(session),
  )
}

pub fn pending(
  ledger: store.Store,
  session: String,
) -> Result(List(Command), String) {
  store.snapshot(ledger, pending_in(_, session))
}

/// Attach the finished result to the user row written by the steering transaction.
pub fn attach_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  seq: Int,
) -> Result(Nil, String) {
  use current <- result.try(read_in(db, session, id))
  case current.status, current.history_seq {
    Running, _ -> Error("shell command is still running")
    _, Some(_) -> Error("shell command is already attached")
    _, None ->
      store.run(
        db,
        "UPDATE shell_commands SET history_seq=? WHERE session=? AND id=?",
        [sqlight.int(seq), sqlight.text(session), sqlight.text(id)],
      )
  }
}

pub fn mark_delivered_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Command, String) {
  use _ <- result.try(
    store.run(
      db,
      "UPDATE shell_commands SET delivery='delivered' WHERE session=? AND id=? AND delivery='pending' AND history_seq>0 AND status!='running'",
      [sqlight.text(session), sqlight.text(id)],
    ),
  )
  read_in(db, session, id)
}

pub fn history_in(
  db: sqlight.Connection,
  session: String,
  first: Int,
  last: Int,
) -> Result(List(Command), String) {
  store.rows(
    db,
    "SELECT "
      <> columns
      <> " FROM shell_commands WHERE session=? AND history_seq>=? AND history_seq<=?",
    [sqlight.text(session), sqlight.int(first), sqlight.int(last)],
    decoder(session),
  )
}

/// Duplicate lookup precedes every mutable admission check, including the UUID age.
pub fn admit(
  ledger: store.Store,
  session: String,
  id: String,
  command: String,
  available: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(#(Command, Bool), Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use prior <- result.try(
        store.rows(
          db,
          "SELECT "
            <> columns
            <> " FROM shell_commands WHERE session=? AND id=?",
          [sqlight.text(session), sqlight.text(id)],
          decoder(session),
        )
        |> refusal.storage,
      )
      case prior {
        [prior, ..] if prior.command == command -> Ok(#(prior, False))
        [_, ..] -> Error(refusal.ShellCommandConflict)
        [] -> {
          use _ <- result.try(operations.validate_id(id, usage.now()))
          use _ <- result.try(
            case
              command != ""
              && string.byte_size(command) <= 16_384
              && !string.contains(command, "\u{0000}")
            {
              True -> Ok(Nil)
              False -> Error(refusal.InvalidShellCommand)
            },
          )
          use _ <- result.try(available(db))
          use pending <- result.try(refusal.storage(pending_in(db, session)))
          // Reserve JSON-escaped command bytes and worst-case 4 KiB preview
          // plus metadata for every future outcome, not only today's preview.
          let reserved =
            list.fold(
              pending,
              string.byte_size(json.to_string(json.string(command))) + 12_288,
              fn(total, c) {
                total
                + string.byte_size(json.to_string(json.string(c.command)))
                + 12_288
              },
            )
          use _ <- result.try(
            case
              list.any(pending, fn(c) { c.status == Running })
              || list.length(pending) >= 32
              || reserved > 524_288
            {
              True -> Error(refusal.ShellCommandBusy)
              False -> Ok(Nil)
            },
          )
          use _ <- result.try(
            store.run(
              db,
              "INSERT INTO shell_commands(session,id,command,status,delivery) VALUES(?,?,?,'running','pending')",
              [sqlight.text(session), sqlight.text(id), sqlight.text(command)],
            )
            |> refusal.storage,
          )
          read_in(db, session, id)
          |> result.map(fn(c) { #(c, True) })
          |> refusal.storage
        }
      }
    })
  })
}

/// Strings reaching storage have already passed the helper's incremental sanitizer.
pub fn append(
  ledger: store.Store,
  session: String,
  id: String,
  text: String,
  truncated: Bool,
) -> Result(Command, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use c <- result.try(read_in(db, session, id))
      case c.status {
        Running -> {
          let text = prefix(text, int.max(0, output_limit - c.output_bytes))
          let preview = case c.output_bytes == string.byte_size(c.output) {
            True ->
              c.output
              <> prefix(
                text,
                int.max(0, preview_limit - string.byte_size(c.output)),
              )
            False -> c.output
          }
          use _ <- result.try(case capture_root(db) {
            Some(root) ->
              write_at(capture_path(root, session, id), c.output_bytes, <<
                text:utf8,
              >>)
            None ->
              insert_chunks(db, session, id, c.output_bytes, <<text:utf8>>)
          })
          use _ <- result.try(
            store.run(
              db,
              "UPDATE shell_commands SET output=?,output_bytes=?,truncated=? WHERE session=? AND id=?",
              [
                sqlight.text(preview),
                sqlight.int(c.output_bytes + string.byte_size(text)),
                sqlight.int(case truncated || c.truncated {
                  True -> 1
                  False -> 0
                }),
                sqlight.text(session),
                sqlight.text(id),
              ],
            ),
          )
          read_in(db, session, id)
        }
        _ -> Ok(c)
      }
    })
  })
}

/// Captures of a database without a file (tests' in-memory stores) stay in
/// rows of at most `chunk_limit` bytes, so a page read loads at most a page
/// plus its two edge rows. Captures written before files were used are rows
/// too, and stay readable.
fn insert_chunks(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Int,
  bytes: BitArray,
) -> Result(Nil, String) {
  let size = bit_array.byte_size(bytes)
  let length = int.min(size, chunk_limit)
  use <- bool.guard(size == 0, Ok(Nil))
  case
    bit_array.slice(bytes, 0, length),
    bit_array.slice(bytes, length, size - length)
  {
    Ok(chunk), Ok(rest) -> {
      use _ <- result.try(
        store.run(
          db,
          "INSERT INTO shell_command_output(session,id,offset,content) VALUES(?,?,?,?)",
          [
            sqlight.text(session),
            sqlight.text(id),
            sqlight.int(offset),
            sqlight.blob(chunk),
          ],
        ),
      )
      insert_chunks(db, session, id, offset + length, rest)
    }
    _, _ -> Error("invalid shell output chunk")
  }
}

/// Where a database file keeps its captures: `shell-output/<session>/<id>`
/// beside it. None for a database without a file.
fn capture_root(db: sqlight.Connection) -> Option(String) {
  case
    store.one(
      db,
      "SELECT file FROM pragma_database_list WHERE name='main'",
      [],
      decode.field(0, decode.string, decode.success),
      "main database is unavailable",
    )
  {
    Ok("") | Error(_) -> None
    Ok(file) -> Some(directory_of(file) <> "/shell-output")
  }
}

fn capture_path(root: String, session: String, id: String) -> String {
  root <> "/" <> session <> "/" <> id
}

/// Flushes a capture file and its name to disk. A command's outcome is only
/// recorded after this returns, so a recorded outcome never outlives its
/// output in a power loss.
pub fn sync(
  ledger: store.Store,
  session: String,
  id: String,
) -> Result(Nil, String) {
  with_root(ledger, fn(root) { sync_file(capture_path(root, session, id)) })
}

/// Removes a deleted session's capture files, after its rows are gone.
pub fn remove_session(
  ledger: store.Store,
  session: String,
) -> Result(Nil, String) {
  with_root(ledger, fn(root) { remove(root <> "/" <> session) })
}

fn with_root(
  ledger: store.Store,
  apply: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  case store.snapshot(ledger, fn(db) { Ok(capture_root(db)) }) {
    Ok(Some(root)) -> apply(root)
    Ok(None) -> Ok(Nil)
    Error(error) -> Error(error)
  }
}

@external(erlang, "filename", "dirname")
fn directory_of(path: String) -> String

fn write_at(path: String, offset: Int, bytes: BitArray) -> Result(Nil, String) {
  shell_capture.write_at(path, offset, bytes)
}

fn read_at(path: String, offset: Int, length: Int) -> Result(BitArray, String) {
  shell_capture.read_at(path, offset, length)
}

fn file_size(path: String) -> Result(Int, String) {
  shell_capture.size(path)
}

fn complete(path: String, size: Int) -> Result(Int, String) {
  shell_capture.complete(path, size)
}

fn truncate(path: String, size: Int) -> Result(Nil, String) {
  shell_capture.truncate(path, size)
}

fn sync_file(path: String) -> Result(Nil, String) {
  shell_capture.sync(path)
}

fn link(source: String, target: String) -> Result(Nil, String) {
  shell_capture.link(source, target)
}

fn remove(path: String) -> Result(Nil, String) {
  shell_capture.remove(path)
}

fn entries(path: String) -> Result(List(String), String) {
  shell_capture.entries(path)
}

pub fn finish(
  ledger: store.Store,
  session: String,
  id: String,
  status: Status,
  exit_code: Option(Int),
  error: Option(String),
) -> Result(Command, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(
      store.run(
        db,
        "UPDATE shell_commands SET status=?,exit_code=?,error=? WHERE session=? AND id=? AND status='running'",
        [
          sqlight.text(status_name(status)),
          sqlight.nullable(sqlight.int, exit_code),
          sqlight.nullable(sqlight.text, error),
          sqlight.text(session),
          sqlight.text(id),
        ],
      ),
    )
    read_in(db, session, id)
  })
}

/// At most `bytes` bytes of `text`, cut back to a UTF-8 boundary and copied
/// so the prefix does not keep `text` alive. Binary slices preserve the
/// boundary without allocating codepoint lists.
pub fn prefix(text: String, bytes: Int) -> String {
  let size = string.byte_size(text)
  case size <= bytes, bytes <= 0 {
    True, _ -> text
    _, True -> ""
    False, False -> {
      let assert Ok(cut) = bit_array.slice(<<text:utf8>>, 0, bytes)
      utf8_prefix(cut)
    }
  }
}

/// The longest prefix of `bytes` that is UTF-8, copied. A cut through a
/// sequence at the end is dropped.
fn utf8_prefix(bytes: BitArray) -> String {
  let from = int.max(0, bit_array.byte_size(bytes) - 3)
  let assert Ok(tail) =
    bit_array.slice(bytes, from, bit_array.byte_size(bytes) - from)
  let assert Ok(kept) =
    bit_array.slice(bytes, 0, from + shell_capture.complete_length(tail))
  let assert Ok(text) = bit_array.to_string(copy(kept))
  text
}

/// The output page from byte `offset`, at most `limit` bytes. An offset past
/// the end or inside a UTF-8 sequence is not a page boundary.
fn slice(text: BitArray, offset: Int, limit: Int) -> Result(String, Refusal) {
  let size = bit_array.byte_size(text)
  use <- bool.guard(
    offset < 0 || offset > size,
    Error(refusal.InvalidShellOutputRange),
  )
  let assert Ok(rest) = bit_array.slice(text, offset, size - offset)
  case rest {
    <<byte, _:bytes>> if byte >= 0x80 && byte < 0xC0 ->
      Error(refusal.InvalidShellOutputRange)
    _ ->
      case bit_array.byte_size(rest) <= limit, limit <= 0 {
        True, _ ->
          bit_array.to_string(rest)
          |> result.replace_error(refusal.InvalidShellOutputRange)
        _, True -> Ok("")
        False, False -> {
          let assert Ok(cut) = bit_array.slice(rest, 0, limit)
          Ok(utf8_prefix(cut))
        }
      }
  }
}

@external(erlang, "binary", "copy")
fn copy(bytes: BitArray) -> BitArray

pub fn output(
  ledger: store.Store,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Option(Int)), Refusal) {
  store.snapshot(ledger, fn(db) {
    use found <- result.try(refusal.storage(find_in(db, session, id)))
    use c <- result.try(option.to_result(found, refusal.ShellCommandNotFound))
    use _ <- result.try(
      case
        offset >= 0
        && offset <= c.output_bytes
        && limit >= 4
        && limit <= preview_limit
      {
        True -> Ok(Nil)
        False -> Error(refusal.InvalidShellOutputRange)
      },
    )
    use #(bytes, start) <- result.try(case capture_root(db) {
      Some(root) ->
        case
          read_at(
            capture_path(root, session, id),
            offset,
            int.min(limit + 4, c.output_bytes - offset),
          )
        {
          Ok(bytes) -> Ok(#(bytes, offset))
          Error("missing") ->
            stored_chunks(db, session, id, offset, limit)
            |> refusal.storage
          Error(error) ->
            Error(refusal.Unavailable("shell output unreadable: " <> error))
        }
      None -> stored_chunks(db, session, id, offset, limit) |> refusal.storage
    })
    use text <- result.try(slice(bytes, offset - start, limit))
    let next = offset + string.byte_size(text)
    use _ <- result.try(case next == offset && offset < c.output_bytes {
      True -> Error(refusal.Unavailable("shell_output_lost"))
      False -> Ok(Nil)
    })
    Ok(
      #(text, case next < c.output_bytes {
        True -> Some(next)
        False -> None
      }),
    )
  })
}

/// The rows covering one page, joined, and the offset the first starts at.
fn stored_chunks(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
) -> Result(#(BitArray, Int), String) {
  use chunks <- result.try(
    store.rows(
      db,
      "SELECT content,offset FROM shell_command_output WHERE session=? AND id=? AND offset>=COALESCE((SELECT MAX(offset) FROM shell_command_output WHERE session=? AND id=? AND offset<=?),0) AND offset<? AND offset+length(content)>? ORDER BY offset",
      [
        sqlight.text(session),
        sqlight.text(id),
        sqlight.text(session),
        sqlight.text(id),
        sqlight.int(offset),
        sqlight.int(offset + limit + 4),
        sqlight.int(offset),
      ],
      {
        use content <- decode.field(0, decode.bit_array)
        use start <- decode.field(1, decode.int)
        decode.success(#(content, start))
      },
    ),
  )
  // At most a page plus its two edge rows of `chunk_limit` bytes each.
  let bytes =
    list.fold(chunks, <<>>, fn(acc, item) { <<acc:bits, item.0:bits>> })
  let start =
    list.first(chunks) |> result.map(fn(c) { c.1 }) |> result.unwrap(offset)
  Ok(#(bytes, start))
}

pub fn encode(c: Command) -> json.Json {
  json.object([
    #("id", json.string(c.id)),
    #("command", json.string(c.command)),
    #("status", json.string(status_name(c.status))),
    #("exit_code", json.nullable(c.exit_code, json.int)),
    #("output", json.string(c.output)),
    #("output_bytes", json.int(c.output_bytes)),
    #("model_text_bytes", json.int(c.model_text_bytes)),
    #("truncated", json.bool(c.truncated)),
    #("error", json.nullable(c.error, json.string)),
    #(
      "history_seq",
      json.nullable(
        case c.history_seq {
          Some(0) -> None
          other -> other
        },
        json.int,
      ),
    ),
    #("delivery", json.string(delivery_name(c.delivery))),
  ])
}

/// A finished command's receipt as its session reads it: the person's own
/// input, posted once under the command's id. A running turn reads it at its
/// next step; a resting session writes it into its transcript at once.
pub fn receipt(session: String, c: Command) -> input.Input {
  input.Input(
    session,
    input.Person,
    letter.Input(letter.Shelled),
    model_text(session, c),
    c.command,
    letter.Attach,
    input.Once(c.id),
  )
}

pub fn model_text(session: String, c: Command) -> String {
  "[Human shell command; not a model tool call]\n$ "
  <> c.command
  <> "\nStatus: "
  <> status_name(c.status)
  <> case c.exit_code {
    Some(code) -> " (exit " <> int.to_string(code) <> ")"
    None -> ""
  }
  <> "\n"
  <> prefix(c.output, 16_384)
  <> "\nRead full retained output with await output.read_shell(\""
  <> c.id
  <> "\", offset=0, limit=4000). Continue with next_offset (UTF-8 bytes). Resource: /sessions/"
  <> session
  <> "/shell-commands/"
  <> c.id
  <> "/output"
  <> case c.truncated {
    True -> "\n[Output truncated at the 16 MiB capture limit.]"
    False -> ""
  }
}

pub fn decode_frame(text: String) -> Result(Frame, String) {
  json.parse(text, {
    use kind <- decode.field("type", decode.string)
    case kind {
      "output" -> {
        use text <- decode.field("text", decode.string)
        use truncated <- decode.field("truncated", decode.bool)
        decode.success(Output(text, truncated))
      }
      "ended" -> {
        use status <- decode.field("status", status_decoder())
        use exit_code <- decode.field("exit_code", decode.optional(decode.int))
        use error <- decode.field("error", decode.optional(decode.string))
        decode.success(Ended(status, exit_code, error))
      }
      _ -> decode.failure(Output("", False), "shell frame")
    }
  })
  |> result.replace_error("invalid shell helper frame")
}

// The shell helper's port: its lifetime, its framed output and the owner's
// stop. Capture files and UTF-8 ranges live in shell_capture.

/// Starts the worker that runs `command` in `cwd` through
/// `priv/python/albedo_user_shell.py`. `receive` stores each frame; `failed`
/// hears why the command ended early. The worker stops the helper when the
/// calling process exits.
pub fn start(
  cwd: String,
  command: String,
  receive: fn(String) -> Result(Nil, String),
  failed: fn(String) -> Nil,
) -> process.Pid {
  let owner = process.self()
  process.spawn_unlinked(fn() {
    process.trap_exits(True)
    let monitor = process.monitor(owner)
    let ran =
      albedo_protect.rescue(fn() {
        case python_tree.local_paths() {
          Error(python_tree.Unavailable(why)) ->
            failed("shell helper error: " <> why)
          Ok(#(python, kernel)) -> {
            let script =
              filename_join(filename_dirname(kernel), "albedo_user_shell.py")
            let port =
              port_program.open(python, [
                port_program.Binary,
                port_program.Packet(4),
                port_program.UseStdio,
                port_program.ExitStatus,
                port_program.Hide,
                port_program.Args(["-u", script]),
                port_program.Env(environment.clean()),
              ])
            json.object([
              #("cwd", json.string(cwd)),
              #("command", json.string(command)),
            ])
            |> json.to_string
            |> bit_array.from_string
            |> port_program.command(port, _)
            let worker = Worker(port:, monitor:, receive:, failed:)
            albedo_protect.finally(fn() { serve(worker, False) }, fn() {
              port_program.close(port)
            })
          }
        }
      })
    case ran {
      Ok(Nil) -> Nil
      Error(crash) ->
        failed(
          "shell helper "
          <> atom.to_string(crash.class)
          <> ": "
          <> albedo_protect.describe(crash.reason),
        )
    }
  })
}

/// Asks the worker to stop its command. The helper ends its process group
/// and the worker reports the end as usual.
pub fn stop(worker: process.Pid) -> Nil {
  process.send(stop_subject(worker), Nil)
}

fn stop_subject(worker: process.Pid) -> process.Subject(Nil) {
  process.unsafely_create_subject(
    worker,
    atom.to_dynamic(atom.create("albedo_shell_stop")),
  )
}

type Worker {
  Worker(
    port: Port,
    monitor: process.Monitor,
    receive: fn(String) -> Result(Nil, String),
    failed: fn(String) -> Nil,
  )
}

type WorkerEvent {
  Frame(BitArray)
  HelperExited(status: Int)
  PortExited(reason: Dynamic)
  OwnerDown
  StopAsked
  Ignored
}

fn worker_events(worker: Worker) -> process.Selector(WorkerEvent) {
  let port = worker.port
  let port_term = dynamic_from(port)
  process.new_selector()
  |> port_program.select(port, fn(event) {
    case event {
      port_program.Data(data) -> Frame(data)
      port_program.Exited(status) -> HelperExited(status)
      _ -> Ignored
    }
  })
  |> process.select_record(atom.create("EXIT"), 2, fn(message) {
    let from = decode.run(message, decode.at([1], decode.dynamic))
    let reason = decode.run(message, decode.at([2], decode.dynamic))
    case from, reason {
      Ok(from), Ok(reason) if from == port_term -> PortExited(reason)
      _, _ -> Ignored
    }
  })
  |> process.select_specific_monitor(worker.monitor, fn(_) { OwnerDown })
  |> process.select_map(stop_subject(process.self()), fn(_) { StopAsked })
}

/// Stores each frame while `ended` is not yet seen. One bounded frame is
/// outstanding: acknowledging only after its storage callback applies
/// backpressure all the way to the child.
fn serve(worker: Worker, ended: Bool) -> Nil {
  case process.selector_receive_forever(worker_events(worker)) {
    Frame(data) -> {
      let text = unchecked_text(data)
      let stored = case albedo_protect.rescue(fn() { worker.receive(text) }) {
        Ok(stored) -> stored
        Error(crash) ->
          Error(
            "shell capture "
            <> atom.to_string(crash.class)
            <> ": "
            <> albedo_protect.describe(crash.reason),
          )
      }
      case stored {
        Ok(Nil) -> {
          let ended = case decode_frame(text) {
            Ok(Ended(..)) -> True
            _ -> ended
          }
          port_program.command(worker.port, <<"ack">>)
          serve(worker, ended)
        }
        Error(reason) -> {
          // Preserve the worker handle until group cleanup finishes. Do not
          // persist more frames after any capture failure.
          port_program.command(worker.port, <<"stop">>)
          port_program.command(worker.port, <<"ack">>)
          drain(worker, reason)
        }
      }
    }
    StopAsked -> {
      port_program.command(worker.port, <<"stop">>)
      serve(worker, ended)
    }
    OwnerDown -> {
      // Closing stdin makes the helper terminate its owned group. It is
      // intentionally not killed: its checked TERM/KILL ladder must finish.
      port_program.close(worker.port)
      worker.failed("session owner stopped")
    }
    HelperExited(_) if ended -> Nil
    HelperExited(code) ->
      worker.failed("shell helper exited: " <> int.to_string(code))
    PortExited(_) if ended -> Nil
    PortExited(reason) ->
      worker.failed("shell helper port: " <> albedo_protect.describe(reason))
    Ignored -> serve(worker, ended)
  }
}

/// A failed capture still owns the child. Drain and acknowledge without
/// retaining output until the helper exits after its checked process-group
/// termination.
fn drain(worker: Worker, reason: String) -> Nil {
  case process.selector_receive_forever(worker_events(worker)) {
    Frame(_) -> {
      port_program.command(worker.port, <<"ack">>)
      drain(worker, reason)
    }
    HelperExited(_) | PortExited(_) -> worker.failed(reason)
    OwnerDown -> {
      port_program.close(worker.port)
      worker.failed("session owner stopped")
    }
    StopAsked -> {
      port_program.command(worker.port, <<"stop">>)
      drain(worker, reason)
    }
    Ignored -> drain(worker, reason)
  }
}

/// A frame as the capture callback reads it. It is not checked here: the
/// callback decodes it and refuses what is not a valid frame.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn dynamic_from(value: a) -> Dynamic

@external(erlang, "filename", "join")
fn filename_join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn filename_dirname(path: String) -> String

/// A fork owns an independent retained copy, mapped by canonical row position.
/// A capture file is immutable once its command is attached to the
/// transcript, so the fork gets a second name for it rather than a copy.
pub fn copy_in(
  db: sqlight.Connection,
  source: String,
  branch: String,
  old: Int,
  new: Int,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO shell_commands(session,id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery) SELECT ?,id,command,status,exit_code,output,output_bytes,truncated,error,?,delivery FROM shell_commands WHERE session=? AND history_seq=?",
      [
        sqlight.text(branch),
        sqlight.int(new),
        sqlight.text(source),
        sqlight.int(old),
      ],
    ),
  )
  use _ <- result.try(
    store.run(
      db,
      "INSERT INTO shell_command_output(session,id,offset,content) SELECT ?,o.id,o.offset,o.content FROM shell_command_output o JOIN shell_commands c ON c.session=o.session AND c.id=o.id WHERE c.session=? AND c.history_seq=?",
      [sqlight.text(branch), sqlight.text(source), sqlight.int(old)],
    ),
  )
  case capture_root(db) {
    None -> Ok(Nil)
    Some(root) -> {
      use ids <- result.try(store.rows(
        db,
        "SELECT id FROM shell_commands WHERE session=? AND history_seq=?",
        [sqlight.text(source), sqlight.int(old)],
        decode.field(0, decode.string, decode.success),
      ))
      list.try_each(ids, fn(id) {
        let path = capture_path(root, source, id)
        case file_size(path) {
          Error("missing") -> Ok(Nil)
          Error(error) -> Error(error)
          Ok(_) -> link(path, capture_path(root, branch, id))
        }
      })
    }
  }
}

/// A newly loaded actor has no live helper handle. Never rerun an orphan.
pub fn interrupt_orphans_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  store.run(
    db,
    "UPDATE shell_commands SET status='interrupted',error='session owner stopped before command completion' WHERE session=? AND status='running'",
    [sqlight.text(session)],
  )
}
