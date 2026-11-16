//// The transfer segment format and the SQLite streaming around it.
////
//// A segment is a sequence of rows. Each row is a 4-byte big-endian length
//// followed by its cells, one per column, in column order:
////
//// - `0`: NULL
//// - `1` and 8 bytes: a signed big-endian integer
//// - `2` and 8 bytes: a big-endian IEEE double
//// - `3`, a 4-byte length, and UTF-8 bytes: TEXT
//// - `4`, a 4-byte length, and bytes: BLOB
////
//// A row is at most 32 MiB. The manifest's digest is the lowercase hex SHA-256
//// of the whole file. Rows stream through statements prepared on the caller's
//// connection, below `sqlight`, which has no streaming API. Every statement is
//// reset and every file closed whether the work returns or crashes.

import albedo/harness/sdk/transfer.{type Segment, type Table, Segment}
import albedo_protect
import gleam/bit_array
import gleam/crypto.{type Hasher}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import sqlight

const row_bytes = 33_554_432

const chunk_bytes = 524_288

const max_int = 9_223_372_036_854_775_807

/// Where an import or discard of one segment stands: the rows done and the
/// byte position of the next one.
pub type Cursor {
  Cursor(rows: Int, bytes: Int)
}

/// How a segment's cells change on the way in. `shifts` add an offset to a
/// number column (NULL, zero and below stay); `rewrites` replace a TEXT or
/// BLOB payload, keeping its type; a `workspaces` column holding `source`, or
/// a path under it, moves to `destination`.
pub type Changes {
  Changes(
    shifts: List(#(String, Int)),
    rewrites: List(#(String, fn(BitArray) -> Result(BitArray, String))),
    workspaces: List(String),
    source: String,
    destination: String,
  )
}

type Cell {
  Null
  Integer(Int)
  Real(Float)
  Text(BitArray)
  Blob(BitArray)
}

type Step {
  Shift(Int)
  Workspace(source: String, destination: String)
  Rewrite(fn(BitArray) -> Result(BitArray, String))
  Reference(Probe)
}

/// A prepared `SELECT 1` over a key, with the positions of its cells in a row.
type Probe {
  Probe(statement: Statement, indexes: List(Int))
}

type Statement

type File

type Row {
  Done
  Values(List(Dynamic))
}

type FileMode {
  Write
  Read
  Binary
  Raw
  Exclusive
  ReadAhead(Int)
}

/// Streams scoped rows from the caller's open SQLite snapshot into a new file.
/// `images` are the hashes the `transfer_images(hash)` view lists.
pub fn export(
  table: Table,
  owner: String,
  db: sqlight.Connection,
  sessions: List(String),
  workspace: String,
  images: List(String),
  output_path: String,
  max_bytes: Int,
) -> Result(Segment, String) {
  case max_bytes >= 0 && max_bytes <= max_int {
    False -> Error("invalid transfer byte limit")
    True -> {
      use <- guard
      use Nil <- result.try(identifier(table.name))
      use columns <- result.try(columns(db, table.name))
      let #(scope, arguments) = scope(sessions, workspace, images)
      let from =
        " FROM " <> quoted(table.name) <> " WHERE (" <> table.filter_sql <> ")"
      let sizes = columns |> list.map(cell_size) |> string.join(" + ")
      let check =
        scope
        <> "SELECT 1"
        <> from
        <> " AND ("
        <> sizes
        <> ") > "
        <> int.to_string(row_bytes)
        <> " LIMIT 1"
      use Nil <- result.try(
        with_statement(db, check, arguments, fn(statement) {
          case step(statement) {
            Ok(Done) -> Ok(Nil)
            Ok(Values(_)) -> Error("transfer row exceeds 32 MiB")
            Error(message) -> Error(message)
          }
        }),
      )
      let select =
        columns
        |> list.map(fn(column) {
          "typeof(" <> quoted(column) <> ")," <> quoted(column)
        })
        |> string.join(",")
      with_statement(
        db,
        scope <> "SELECT " <> select <> from,
        arguments,
        fn(statement) {
          use #(rows, bytes, digest) <- result.map(export_file(
            statement,
            output_path,
            max_bytes,
          ))
          Segment(
            owner,
            table.name,
            table.version,
            columns,
            rows,
            bytes,
            digest,
          )
        },
      )
    }
  }
}

/// The segment `export` would describe for `table`, without its rows: the
/// owner, table, version and columns a target's staging checks.
pub fn shape(
  table: Table,
  owner: String,
  db: sqlight.Connection,
) -> Result(Segment, String) {
  use <- guard
  use Nil <- result.try(identifier(table.name))
  use columns <- result.map(columns(db, table.name))
  Segment(owner, table.name, table.version, columns, 0, 0, "")
}

/// Writes every row to a new file. A failed or crashed export leaves no file.
fn export_file(
  statement: Statement,
  path: String,
  max_bytes: Int,
) -> Result(#(Int, Int, String), String) {
  use file <- result.try(opened(path, [Write, Binary, Raw, Exclusive]))
  let written =
    attempt(fn() {
      use #(rows, bytes, hasher) <- result.try(export_rows(
        statement,
        file,
        max_bytes,
        0,
        0,
        crypto.new_hasher(crypto.Sha256),
      ))
      use Nil <- result.try(checked(file_sync(file)))
      use Nil <- result.try(checked(file_close(file)))
      Ok(#(rows, bytes, hex(hasher)))
    })
  case written {
    Ok(written) -> Ok(written)
    Error(message) -> {
      file_close(file)
      file_delete(path)
      Error(message)
    }
  }
}

fn export_rows(
  statement: Statement,
  file: File,
  max_bytes: Int,
  rows: Int,
  bytes: Int,
  hasher: Hasher,
) -> Result(#(Int, Int, Hasher), String) {
  use row <- result.try(step(statement))
  case row {
    Done -> Ok(#(rows, bytes, hasher))
    Values(values) -> {
      use cells <- result.try(encode_cells(values, <<>>))
      let size = bit_array.byte_size(cells)
      use Nil <- result.try(require(
        size <= row_bytes,
        "transfer row exceeds 32 MiB",
      ))
      use Nil <- result.try(require(
        bytes + 4 + size <= max_bytes,
        "transfer section exceeds byte limit",
      ))
      use hasher <- result.try(write_chunks(file, <<size:32>>, hasher))
      use hasher <- result.try(write_chunks(file, cells, hasher))
      export_rows(
        statement,
        file,
        max_bytes,
        rows + 1,
        bytes + 4 + size,
        hasher,
      )
    }
  }
}

/// `typeof(column), column` pairs, as the export query selects them.
fn encode_cells(
  values: List(Dynamic),
  encoded: BitArray,
) -> Result(BitArray, String) {
  case values {
    [] -> Ok(encoded)
    [kind, value, ..rest] -> {
      use cell <- result.try(read_cell(kind, value))
      encode_cells(rest, <<encoded:bits, encode_cell(cell):bits>>)
    }
    [_] -> Error("invalid SQLite transfer cell")
  }
}

fn read_cell(kind: Dynamic, value: Dynamic) -> Result(Cell, String) {
  let invalid = Error("invalid SQLite transfer cell")
  case decode.run(kind, decode.string) {
    Ok("null") -> Ok(Null)
    Ok("integer") ->
      decode.run(value, decode.int)
      |> result.map(Integer)
      |> result.replace_error("invalid SQLite transfer cell")
    Ok("real") ->
      decode.run(value, decode.float)
      |> result.map(Real)
      |> result.replace_error("invalid SQLite transfer cell")
    Ok("text") ->
      case decode.run(value, decode.bit_array) {
        Ok(text) -> {
          use Nil <- result.map(valid_utf8(text))
          Text(text)
        }
        Error(_) -> invalid
      }
    Ok("blob") ->
      decode.run(value, decode.bit_array)
      |> result.map(Blob)
      |> result.replace_error("invalid SQLite transfer cell")
    _ -> invalid
  }
}

fn encode_cell(cell: Cell) -> BitArray {
  case cell {
    Null -> <<0>>
    Integer(value) -> <<1, value:64-big>>
    Real(value) -> <<2, value:float-64-big>>
    Text(value) -> <<3, bit_array.byte_size(value):32, value:bits>>
    Blob(value) -> <<4, bit_array.byte_size(value):32, value:bits>>
  }
}

/// Writes `bytes` in chunks of at most `chunk_bytes`, hashing what it writes.
fn write_chunks(
  file: File,
  bytes: BitArray,
  hasher: Hasher,
) -> Result(Hasher, String) {
  let size = bit_array.byte_size(bytes)
  case size {
    0 -> Ok(hasher)
    _ -> {
      let length = int.min(size, chunk_bytes)
      let assert Ok(chunk) = bit_array.slice(bytes, 0, length)
      let assert Ok(rest) = bit_array.slice(bytes, length, size - length)
      use Nil <- result.try(checked(file_write(file, chunk)))
      write_chunks(file, rest, crypto.hash_chunk(hasher, chunk))
    }
  }
}

fn columns(
  db: sqlight.Connection,
  name: String,
) -> Result(List(String), String) {
  use rows <- result.try(all_rows(
    db,
    "PRAGMA table_info(" <> quoted(name) <> ")",
  ))
  use names <- result.try(
    list.try_map(rows, fn(row) {
      case row {
        [_, name, ..] ->
          case decode.run(name, decode.string) {
            Ok(name) -> identifier(name) |> result.replace(name)
            Error(_) -> Error("invalid transfer SQL identifier")
          }
        _ -> Error("invalid SQLite column metadata")
      }
    }),
  )
  use Nil <- result.map(require(names != [], "transfer table has no columns"))
  names
}

fn cell_size(column: String) -> String {
  let column = quoted(column)
  "CASE typeof("
  <> column
  <> ") WHEN 'null' THEN 1 "
  <> "WHEN 'integer' THEN 9 WHEN 'real' THEN 9 ELSE 5 + length(CAST("
  <> column
  <> " AS BLOB)) END"
}

fn scope(
  sessions: List(String),
  workspace: String,
  images: List(String),
) -> #(String, List(String)) {
  let values = case sessions {
    [] -> "SELECT NULL WHERE 0"
    _ -> "VALUES " <> string.join(list.map(sessions, fn(_) { "(?)" }), ",")
  }
  #(
    "WITH transfer_scope(id) AS ("
      <> values
      <> "), transfer_workspace(path) AS (VALUES (?)), "
      <> "transfer_images(hash) AS (SELECT value FROM json_each(?)) ",
    list.append(sessions, [
      workspace,
      json.to_string(json.array(images, json.string)),
    ]),
  )
}

/// `^[A-Za-z_][A-Za-z0-9_]*$`, in ASCII.
fn identifier(name: String) -> Result(Nil, String) {
  let valid = case bit_array.from_string(name) {
    <<first, rest:bytes>> -> leading(first) && trailing(rest)
    _ -> False
  }
  require(valid, "invalid transfer SQL identifier")
}

fn leading(byte: Int) -> Bool {
  { byte >= 65 && byte <= 90 } || { byte >= 97 && byte <= 122 } || byte == 95
}

fn trailing(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> ->
      { leading(byte) || { byte >= 48 && byte <= 57 } } && trailing(rest)
    _ -> False
  }
}

fn quoted(name: String) -> String {
  "\"" <> name <> "\""
}

/// Runs `run` on a statement prepared and bound for it, and resets the
/// statement afterwards, also when `run` crashes.
fn with_statement(
  db: sqlight.Connection,
  sql: String,
  arguments: List(String),
  run: fn(Statement) -> Result(a, String),
) -> Result(a, String) {
  use statement <- result.try(
    prepare(db, sql) |> result.replace_error("cannot prepare transfer query"),
  )
  let outcome =
    attempt(fn() {
      use Nil <- result.try(checked(bind(statement, arguments)))
      run(statement)
    })
  reset(statement)
  outcome
}

fn step(statement: Statement) -> Result(Row, String) {
  let row = esqlite_step(statement)
  case decode.run(row, decode.list(decode.dynamic)) {
    Ok(values) -> Ok(Values(values))
    Error(_) ->
      case row == atom.to_dynamic(atom.create("$done")) {
        True -> Ok(Done)
        False -> Error("cannot read transfer query")
      }
  }
}

/// Checks the complete segment with memory bounded by one encoded row.
pub fn verify(path: String, segment: Segment) -> Result(Nil, String) {
  use <- guard
  let Segment(columns:, rows:, bytes:, digest:, ..) = segment
  use Nil <- result.try(require(
    rows >= 0 && bytes >= 0 && bytes <= max_int,
    "invalid transfer manifest counts",
  ))
  use Nil <- result.try(require(
    columns != [],
    "transfer manifest has no columns",
  ))
  use _ <- result.try(list.try_map(columns, identifier))
  use file <- with_file(path, [Read, Binary, Raw, ReadAhead(chunk_bytes)])
  use hasher <- result.try(verify_rows(
    file,
    list.length(columns),
    rows,
    bytes,
    crypto.new_hasher(crypto.Sha256),
  ))
  require(hex(hasher) == digest, "transfer digest mismatch")
}

fn verify_rows(
  file: File,
  columns: Int,
  rows: Int,
  bytes: Int,
  hasher: Hasher,
) -> Result(Hasher, String) {
  case rows, bytes {
    0, 0 -> {
      use Nil <- result.map(require(
        read(file, 1) == Ok(None),
        "trailing transfer bytes",
      ))
      hasher
    }
    _, _ if rows > 0 && bytes >= 4 -> {
      use #(header, hasher) <- result.try(read_hashed(file, 4, hasher, <<>>))
      let assert <<size:32>> = header
      use Nil <- result.try(require(
        size <= row_bytes && size <= bytes - 4,
        "invalid transfer row length",
      ))
      use #(row, hasher) <- result.try(read_hashed(file, size, hasher, <<>>))
      use Nil <- result.try(verify_cells(row, columns))
      verify_rows(file, columns, rows - 1, bytes - size - 4, hasher)
    }
    _, _ -> Error("transfer row or byte count mismatch")
  }
}

fn read_hashed(
  file: File,
  size: Int,
  hasher: Hasher,
  read_so_far: BitArray,
) -> Result(#(BitArray, Hasher), String) {
  case size {
    0 -> Ok(#(read_so_far, hasher))
    _ ->
      case read(file, int.min(size, chunk_bytes)) {
        Ok(Some(bytes)) if bytes != <<>> ->
          read_hashed(
            file,
            size - bit_array.byte_size(bytes),
            crypto.hash_chunk(hasher, bytes),
            <<read_so_far:bits, bytes:bits>>,
          )
        _ -> Error("truncated or unreadable transfer segment")
      }
  }
}

fn verify_cells(row: BitArray, columns: Int) -> Result(Nil, String) {
  case row, columns {
    <<>>, 0 -> Ok(Nil)
    <<0, rest:bytes>>, n if n > 0 -> verify_cells(rest, n - 1)
    <<1, _:64-big-signed, rest:bytes>>, n if n > 0 -> verify_cells(rest, n - 1)
    <<2, _:float-64-big, rest:bytes>>, n if n > 0 -> verify_cells(rest, n - 1)
    <<3, size:32, value:bytes-size(size), rest:bytes>>, n if n > 0 -> {
      use Nil <- result.try(valid_utf8(value))
      verify_cells(rest, n - 1)
    }
    <<4, size:32, _:bytes-size(size), rest:bytes>>, n if n > 0 ->
      verify_cells(rest, n - 1)
    _, _ -> Error("invalid transfer row cells")
  }
}

fn valid_utf8(value: BitArray) -> Result(Nil, String) {
  case bit_array.to_string(value) {
    Ok(_) -> Ok(Nil)
    Error(Nil) -> Error("invalid UTF-8 transfer text")
  }
}

/// Reads at most one transfer chunk; EOF returns an empty bit array.
pub fn read_chunk(path: String, offset: Int) -> Result(BitArray, String) {
  case offset >= 0 && offset <= max_int {
    False -> Error("invalid transfer chunk offset")
    True -> {
      use <- guard
      use file <- with_file(path, [Read, Binary, Raw])
      case decode_read(file_pread(file, offset, chunk_bytes)) {
        Ok(Some(bytes)) -> Ok(bytes)
        Ok(None) -> Ok(<<>>)
        Error(Nil) -> Error("cannot read transfer chunk")
      }
    }
  }
}

fn opened(path: String, modes: List(FileMode)) -> Result(File, String) {
  file_open(path, modes) |> result.replace_error("cannot open transfer segment")
}

/// Runs `run` on the opened file and closes it afterwards, also when `run`
/// crashes.
fn with_file(
  path: String,
  modes: List(FileMode),
  run: fn(File) -> Result(a, String),
) -> Result(a, String) {
  use file <- result.try(opened(path, modes))
  let outcome = attempt(fn() { run(file) })
  file_close(file)
  outcome
}

/// `{ok, Bytes}` as `Some`, `eof` as `None`.
fn read(file: File, size: Int) -> Result(Option(BitArray), Nil) {
  decode_read(file_read(file, size))
}

fn decode_read(answer: Dynamic) -> Result(Option(BitArray), Nil) {
  let ok = {
    use tag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case atom.to_string(tag) {
      "ok" -> decode.success(Some(bytes))
      _ -> decode.failure(None, "ok")
    }
  }
  case decode.run(answer, ok) {
    Ok(bytes) -> Ok(bytes)
    Error(_) ->
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Ok(None)
        False -> Error(Nil)
      }
  }
}

fn checked(answer: Dynamic) -> Result(Nil, String) {
  require(
    answer == atom.to_dynamic(atom.create("ok")),
    "transfer SQLite or file operation failed",
  )
}

fn require(holds: Bool, message: String) -> Result(Nil, String) {
  case holds {
    True -> Ok(Nil)
    False -> Error(message)
  }
}

fn hex(hasher: Hasher) -> String {
  crypto.digest(hasher) |> bit_array.base16_encode |> string.lowercase
}

/// A crash anywhere in `run` answers one generic error, as a refused
/// transfer, rather than ending the caller.
fn guard(run: fn() -> Result(a, String)) -> Result(a, String) {
  attempt(run)
}

fn attempt(run: fn() -> Result(a, String)) -> Result(a, String) {
  case albedo_protect.attempt(run) {
    Ok(outcome) -> outcome
    Error(_) -> Error("invalid transfer data or operation")
  }
}

// ---- insert ----------------------------------------------------------------

/// Reads the whole segment: the largest value in each shifted column, and,
/// when `check` is set, whether a row's unique key (shifted and rewritten
/// columns aside) already exists in `db`.
pub fn survey(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  check: Bool,
) -> Result(#(List(#(String, Int)), Bool), String) {
  use <- guard
  let Segment(name:, columns:, rows:, ..) = segment
  use Nil <- result.try(identifier(name))
  let shifted =
    changes.shifts
    |> list.map(fn(shift) { shift.0 })
    |> list.filter(list.contains(columns, _))
  let skipped =
    list.append(shifted, list.map(changes.rewrites, fn(rewrite) { rewrite.0 }))
  use probes <- result.try(case check {
    False -> Ok([])
    True -> {
      use keys <- result.try(unique_keys(db, name))
      keys
      |> list.filter(fn(key) {
        list.all(key.1, list.contains(columns, _))
        && !list.any(key.1, list.contains(skipped, _))
      })
      |> list.try_map(fn(key) { probe(db, name, key.1, columns) })
    }
  })
  use plan <- result.try(plan(
    db,
    name,
    columns,
    Changes(..changes, shifts: [], rewrites: []),
  ))
  use indexes <- result.try(list.try_map(shifted, index_of(_, columns)))
  use #(_, #(maxima, found)) <- result.map(
    rows_from(
      path,
      Cursor(0, 0),
      rows,
      rows,
      max_int,
      #(list.map(indexes, fn(_) { 0 }), False),
      fn(cells, state) {
        let #(maxima, found) = state
        use changed <- result.try(transform(name, columns, cells, plan))
        let maxima =
          list.map2(indexes, maxima, fn(index, maximum) {
            int.max(maximum, integer_at(index, cells))
          })
        use found <- result.map(case found {
          True -> Ok(True)
          False -> any_exists(probes, changed)
        })
        #(maxima, found)
      },
    ),
  )
  #(list.zip(shifted, maxima), found)
}

fn any_exists(probes: List(Probe), cells: List(Cell)) -> Result(Bool, String) {
  case probes {
    [] -> Ok(False)
    [probe, ..rest] ->
      case exists(probe, cells) {
        Ok(True) -> Ok(True)
        Ok(False) -> any_exists(rest, cells)
        Error(message) -> Error(message)
      }
  }
}

/// Inserts the segment's rows from `from`, at most `max_rows` of them and
/// about `max_bytes`, in the caller's transaction; `keep` keeps a row already
/// there. A nullable reference declared ON DELETE SET NULL to a row `db`
/// lacks becomes NULL.
pub fn insert(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  keep: Bool,
  from: Cursor,
  max_rows: Int,
  max_bytes: Int,
) -> Result(Cursor, String) {
  use <- guard
  let Segment(name:, columns:, rows:, ..) = segment
  use Nil <- result.try(identifier(name))
  use plan <- result.try(plan(db, name, columns, changes))
  let verb = case keep {
    True -> "INSERT OR IGNORE INTO "
    False -> "INSERT INTO "
  }
  let sql =
    verb
    <> quoted(name)
    <> "("
    <> string.join(list.map(columns, quoted), ",")
    <> ") VALUES("
    <> string.join(list.map(columns, fn(_) { "?" }), ",")
    <> ")"
  use statement <- result.try(prepared(db, sql))
  use #(cursor, Nil) <- result.map(
    rows_from(path, from, rows, max_rows, max_bytes, Nil, fn(cells, _) {
      use changed <- result.try(transform(name, columns, cells, plan))
      write_row(db, statement, name, changed)
    }),
  )
  cursor
}

/// Deletes the rows `insert` added, with the same bounds: by each row's
/// primary or first unique key, or one row equal in every column.
pub fn discard(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  from: Cursor,
  max_rows: Int,
  max_bytes: Int,
) -> Result(Cursor, String) {
  use <- guard
  let Segment(name:, columns:, rows:, ..) = segment
  use Nil <- result.try(identifier(name))
  use plan <- result.try(plan(db, name, columns, changes))
  use keys <- result.try(unique_keys(db, name))
  let #(key, condition) = case
    list.filter(keys, fn(key) { list.all(key.1, list.contains(columns, _)) })
  {
    [#(_, first), ..] -> #(first, matching(first))
    // Without a key, one row equal in every column: a copy the target had
    // before is not this row.
    [] -> #(
      columns,
      "rowid=(SELECT rowid FROM "
        <> quoted(name)
        <> " WHERE "
        <> matching(columns)
        <> " LIMIT 1)",
    )
  }
  use statement <- result.try(prepared(
    db,
    "DELETE FROM " <> quoted(name) <> " WHERE " <> condition,
  ))
  use indexes <- result.try(list.try_map(key, index_of(_, columns)))
  use #(cursor, Nil) <- result.map(
    rows_from(path, from, rows, max_rows, max_bytes, Nil, fn(cells, _) {
      use changed <- result.try(transform(name, columns, cells, plan))
      write_row(db, statement, name, list.map(indexes, cell_at(_, changed)))
    }),
  )
  cursor
}

fn matching(columns: List(String)) -> String {
  columns
  |> list.map(fn(column) { quoted(column) <> " IS ?" })
  |> string.join(" AND ")
}

fn rows_from(
  path: String,
  from: Cursor,
  total: Int,
  max_rows: Int,
  max_bytes: Int,
  state: a,
  each: fn(List(Cell), a) -> Result(a, String),
) -> Result(#(Cursor, a), String) {
  use file <- with_file(path, [Read, Binary, Raw, ReadAhead(chunk_bytes)])
  use Nil <- result.try(case file_position(file, from.bytes) {
    Ok(position) if position == from.bytes -> Ok(Nil)
    _ -> Error("cannot seek in transfer segment")
  })
  next_row(file, from, total, max_rows, max_bytes, state, each)
}

fn next_row(
  file: File,
  cursor: Cursor,
  total: Int,
  left: Int,
  room: Int,
  state: a,
  each: fn(List(Cell), a) -> Result(a, String),
) -> Result(#(Cursor, a), String) {
  case cursor.rows >= total || left <= 0 || room <= 0 {
    True -> Ok(#(cursor, state))
    False -> {
      let truncated = "truncated or unreadable transfer segment"
      use size <- result.try(case read(file, 4) {
        Ok(Some(<<size:32>>)) if size <= row_bytes -> Ok(size)
        _ -> Error(truncated)
      })
      use row <- result.try(case read(file, size) {
        Ok(Some(row)) ->
          case bit_array.byte_size(row) == size {
            True -> Ok(row)
            False -> Error(truncated)
          }
        _ -> Error(truncated)
      })
      use cells <- result.try(decode_cells(row, []))
      use state <- result.try(each(cells, state))
      next_row(
        file,
        Cursor(cursor.rows + 1, cursor.bytes + 4 + size),
        total,
        left - 1,
        room - 4 - size,
        state,
        each,
      )
    }
  }
}

fn decode_cells(
  row: BitArray,
  cells: List(Cell),
) -> Result(List(Cell), String) {
  case row {
    <<>> -> Ok(list.reverse(cells))
    <<0, rest:bytes>> -> decode_cells(rest, [Null, ..cells])
    <<1, value:64-big-signed, rest:bytes>> ->
      decode_cells(rest, [Integer(value), ..cells])
    <<2, value:float-64-big, rest:bytes>> ->
      decode_cells(rest, [Real(value), ..cells])
    <<3, size:32, value:bytes-size(size), rest:bytes>> ->
      decode_cells(rest, [Text(value), ..cells])
    <<4, size:32, value:bytes-size(size), rest:bytes>> ->
      decode_cells(rest, [Blob(value), ..cells])
    _ -> Error("invalid transfer row cells")
  }
}

/// What happens to each column's cell, in column order. A nullable reference
/// declared ON DELETE SET NULL to a row this database lacks becomes NULL, as it
/// would had that row been deleted here.
fn plan(
  db: sqlight.Connection,
  name: String,
  columns: List(String),
  changes: Changes,
) -> Result(List(List(Step)), String) {
  use nulls <- result.map(set_null_references(db, name))
  list.map(columns, fn(column) {
    list.flatten([
      list.filter_map(changes.shifts, fn(shift) {
        case shift.0 == column {
          True -> Ok(Shift(shift.1))
          False -> Error(Nil)
        }
      }),
      case list.contains(changes.workspaces, column) {
        True -> [Workspace(changes.source, changes.destination)]
        False -> []
      },
      list.filter_map(changes.rewrites, fn(rewrite) {
        case rewrite.0 == column {
          True -> Ok(Rewrite(rewrite.1))
          False -> Error(Nil)
        }
      }),
      list.filter_map(nulls, fn(null) {
        case null.0 == column {
          True -> Ok(Reference(null.1))
          False -> Error(Nil)
        }
      }),
    ])
  })
}

fn transform(
  name: String,
  columns: List(String),
  cells: List(Cell),
  plan: List(List(Step)),
) -> Result(List(Cell), String) {
  case columns, cells, plan {
    [column, ..columns], [cell, ..cells], [steps, ..plan] -> {
      use cell <- result.try(
        list.try_fold(steps, cell, fn(cell, step) {
          change(name, column, step, cell)
        }),
      )
      use rest <- result.map(transform(name, columns, cells, plan))
      [cell, ..rest]
    }
    _, _, _ -> Ok([])
  }
}

/// Numbers start at 1: zero and below are sentinels and stay.
fn change(
  name: String,
  column: String,
  step: Step,
  cell: Cell,
) -> Result(Cell, String) {
  case step, cell {
    Shift(_), Null -> Ok(Null)
    Shift(offset), Integer(value) if value > 0 -> {
      use Nil <- result.map(require(
        value <= max_int - offset,
        "shifted transfer number overflows",
      ))
      Integer(value + offset)
    }
    Shift(_), Integer(value) -> Ok(Integer(value))
    Shift(_), _ ->
      Error(name <> "." <> column <> " holds a value that is not a number")
    Workspace(source, destination), Text(value) ->
      Ok(Text(moved(value, source, destination)))
    Workspace(..), _ -> Ok(cell)
    Rewrite(rewrite), Text(value) -> {
      use new <- result.try(rewritten(name, column, rewrite, value))
      use Nil <- result.map(valid_utf8(new))
      Text(new)
    }
    Rewrite(rewrite), Blob(value) ->
      rewritten(name, column, rewrite, value) |> result.map(Blob)
    Rewrite(_), _ -> Ok(cell)
    Reference(_), Null -> Ok(Null)
    Reference(probe), _ -> {
      use found <- result.map(exists(probe, [cell]))
      case found {
        True -> cell
        False -> Null
      }
    }
  }
}

fn moved(value: BitArray, source: String, destination: String) -> BitArray {
  let source = bit_array.from_string(source)
  let size = bit_array.byte_size(source)
  case value {
    _ if value == source -> bit_array.from_string(destination)
    <<prefix:bytes-size(size), "/":utf8, rest:bytes>> if prefix == source -> <<
      destination:utf8,
      "/":utf8,
      rest:bits,
    >>
    _ -> value
  }
}

fn rewritten(
  name: String,
  column: String,
  rewrite: fn(BitArray) -> Result(BitArray, String),
  value: BitArray,
) -> Result(BitArray, String) {
  rewrite(value)
  |> result.map_error(fn(reason) { name <> "." <> column <> ": " <> reason })
}

fn write_row(
  db: sqlight.Connection,
  statement: Statement,
  name: String,
  cells: List(Cell),
) -> Result(Nil, String) {
  let outcome =
    attempt(fn() {
      use Nil <- result.try(bind_cells(statement, 1, cells))
      let answer = esqlite_step(statement)
      case answer == atom.to_dynamic(atom.create("$done")) {
        True -> Ok(Nil)
        False -> Error(name <> ": " <> error_message(db))
      }
    })
  reset(statement)
  outcome
}

fn bind_cells(
  statement: Statement,
  index: Int,
  cells: List(Cell),
) -> Result(Nil, String) {
  case cells {
    [] -> Ok(Nil)
    [cell, ..rest] -> {
      let answer = case cell {
        Null -> bind_null(statement, index)
        Integer(value) -> bind_int64(statement, index, value)
        Real(value) -> bind_double(statement, index, value)
        Text(value) -> bind_text(statement, index, value)
        Blob(value) -> bind_blob(statement, index, value)
      }
      use Nil <- result.try(checked(answer))
      bind_cells(statement, index + 1, rest)
    }
  }
}

fn probe(
  db: sqlight.Connection,
  name: String,
  key: List(String),
  columns: List(String),
) -> Result(Probe, String) {
  let sql =
    "SELECT 1 FROM "
    <> quoted(name)
    <> " WHERE "
    <> string.join(
      list.map(key, fn(column) { quoted(column) <> "=?" }),
      " AND ",
    )
    <> " LIMIT 1"
  use statement <- result.try(prepared(db, sql))
  use indexes <- result.map(list.try_map(key, index_of(_, columns)))
  Probe(statement, indexes)
}

/// Whether a row with these key cells exists; a NULL key cell never matches.
fn exists(probe: Probe, cells: List(Cell)) -> Result(Bool, String) {
  let key = list.map(probe.indexes, cell_at(_, cells))
  case list.contains(key, Null) {
    True -> Ok(False)
    False -> {
      let outcome =
        attempt(fn() {
          use Nil <- result.try(bind_cells(probe.statement, 1, key))
          case step(probe.statement) {
            Ok(Done) -> Ok(False)
            Ok(Values([_])) -> Ok(True)
            _ -> Error("cannot read transfer query")
          }
        })
      reset(probe.statement)
      outcome
    }
  }
}

/// The table's unique keys, primary key first, as `#(origin, columns)`.
fn unique_keys(
  db: sqlight.Connection,
  name: String,
) -> Result(List(#(String, List(String))), String) {
  use info <- result.try(all_rows(
    db,
    "PRAGMA table_info(" <> quoted(name) <> ")",
  ))
  let primary =
    list.filter_map(info, fn(row) {
      case row {
        [_, column, kind, _, _, pk] ->
          case
            decode.run(column, decode.string),
            decode.run(kind, decode.string),
            decode.run(pk, decode.int)
          {
            Ok(column), Ok(kind), Ok(pk) if pk > 0 -> Ok(#(column, kind))
            _, _, _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  let row_id = case primary {
    [#(column, kind)] ->
      case string.uppercase(kind) {
        "INTEGER" -> [#("pk", [column])]
        _ -> []
      }
    _ -> []
  }
  use listed <- result.try(all_rows(
    db,
    "PRAGMA index_list(" <> quoted(name) <> ")",
  ))
  use indexes <- result.map(
    list.try_map(
      list.filter_map(listed, fn(row) {
        case row {
          [_, index, unique, origin, partial] ->
            case
              decode.run(index, decode.string),
              decode.run(unique, decode.int),
              decode.run(origin, decode.string),
              decode.run(partial, decode.int)
            {
              Ok(index), Ok(1), Ok(origin), Ok(0) -> Ok(#(origin, index))
              _, _, _, _ -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      }),
      fn(entry) {
        index_columns(db, entry.1)
        |> result.map(fn(columns) { #(entry.0, columns) })
      },
    ),
  )
  let keys =
    list.append(
      row_id,
      list.filter_map(indexes, fn(entry) {
        case entry.1 {
          Some(columns) -> Ok(#(entry.0, columns))
          None -> Error(Nil)
        }
      }),
    )
  list.sort(keys, fn(left, right) {
    case left.0 == "pk", right.0 == "pk" {
      True, False -> order.Lt
      False, True -> order.Gt
      _, _ -> order.Eq
    }
  })
}

/// An index's columns, or `None` for an index over an expression.
fn index_columns(
  db: sqlight.Connection,
  index: String,
) -> Result(Option(List(String)), String) {
  use rows <- result.map(all_rows(
    db,
    "PRAGMA index_info(" <> quoted(index) <> ")",
  ))
  let names =
    list.filter_map(rows, fn(row) {
      case row {
        [_, _, name] -> Ok(decode.run(name, decode.string))
        _ -> Error(Nil)
      }
    })
  case list.any(names, result.is_error) {
    True -> None
    False -> Some(result.values(names))
  }
}

/// Single-column references declared ON DELETE SET NULL, by column.
fn set_null_references(
  db: sqlight.Connection,
  name: String,
) -> Result(List(#(String, Probe)), String) {
  use references <- result.try(all_rows(
    db,
    "PRAGMA foreign_key_list(" <> quoted(name) <> ")",
  ))
  let ids =
    list.filter_map(references, fn(row) {
      case row {
        [id, ..] -> decode.run(id, decode.int) |> result.replace_error(Nil)
        _ -> Error(Nil)
      }
    })
  list.filter_map(references, fn(row) {
    case row {
      [id, sequence, parent, from, to, _, on_delete, _] ->
        case
          decode.run(id, decode.int),
          decode.run(sequence, decode.int),
          decode.run(parent, decode.string),
          decode.run(from, decode.string),
          decode.run(to, decode.string),
          decode.run(on_delete, decode.string)
        {
          Ok(id), Ok(0), Ok(parent), Ok(from), Ok(to), Ok("SET NULL") ->
            case list.count(ids, fn(other) { other == id }) {
              1 -> Ok(#(from, parent, to))
              _ -> Error(Nil)
            }
          _, _, _, _, _, _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> list.try_map(fn(reference) {
    let #(from, parent, to) = reference
    probe(db, parent, [to], [to]) |> result.map(fn(probe) { #(from, probe) })
  })
}

fn all_rows(
  db: sqlight.Connection,
  sql: String,
) -> Result(List(List(Dynamic)), String) {
  with_statement(db, sql, [], collect_rows(_, []))
}

fn collect_rows(
  statement: Statement,
  rows: List(List(Dynamic)),
) -> Result(List(List(Dynamic)), String) {
  use row <- result.try(step(statement))
  case row {
    Done -> Ok(list.reverse(rows))
    Values(values) -> collect_rows(statement, [values, ..rows])
  }
}

fn prepared(db: sqlight.Connection, sql: String) -> Result(Statement, String) {
  prepare(db, sql)
  |> result.replace_error(
    "cannot prepare transfer statement: " <> error_message(db),
  )
}

fn error_message(db: sqlight.Connection) -> String {
  decode.run(error_info(db), decode.at([atom.create("errmsg")], decode.string))
  |> result.unwrap("")
}

fn index_of(column: String, columns: List(String)) -> Result(Int, String) {
  index_from(column, columns, 1)
}

fn index_from(
  column: String,
  columns: List(String),
  index: Int,
) -> Result(Int, String) {
  case columns {
    [first, ..] if first == column -> Ok(index)
    [_, ..rest] -> index_from(column, rest, index + 1)
    [] -> Error("transfer column is missing")
  }
}

fn cell_at(index: Int, cells: List(Cell)) -> Cell {
  let assert Ok(cell) = list.drop(cells, index - 1) |> list.first
  cell
}

fn integer_at(index: Int, cells: List(Cell)) -> Int {
  case cell_at(index, cells) {
    Integer(value) -> value
    _ -> 0
  }
}

// The SQLite driver below `sqlight`, which has no streaming statements.

@external(erlang, "esqlite3", "prepare")
fn prepare(db: sqlight.Connection, sql: String) -> Result(Statement, Dynamic)

@external(erlang, "esqlite3", "bind")
fn bind(statement: Statement, arguments: List(String)) -> Dynamic

@external(erlang, "esqlite3", "step")
fn esqlite_step(statement: Statement) -> Dynamic

@external(erlang, "esqlite3", "reset")
fn reset(statement: Statement) -> Dynamic

@external(erlang, "esqlite3", "bind_null")
fn bind_null(statement: Statement, index: Int) -> Dynamic

@external(erlang, "esqlite3", "bind_int64")
fn bind_int64(statement: Statement, index: Int, value: Int) -> Dynamic

@external(erlang, "esqlite3", "bind_double")
fn bind_double(statement: Statement, index: Int, value: Float) -> Dynamic

@external(erlang, "esqlite3", "bind_text")
fn bind_text(statement: Statement, index: Int, value: BitArray) -> Dynamic

@external(erlang, "esqlite3", "bind_blob")
fn bind_blob(statement: Statement, index: Int, value: BitArray) -> Dynamic

@external(erlang, "esqlite3", "error_info")
fn error_info(db: sqlight.Connection) -> Dynamic

@external(erlang, "file", "open")
fn file_open(path: String, modes: List(FileMode)) -> Result(File, Dynamic)

@external(erlang, "file", "read")
fn file_read(file: File, size: Int) -> Dynamic

@external(erlang, "file", "pread")
fn file_pread(file: File, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "write")
fn file_write(file: File, bytes: BitArray) -> Dynamic

@external(erlang, "file", "position")
fn file_position(file: File, position: Int) -> Result(Int, Dynamic)

@external(erlang, "file", "sync")
fn file_sync(file: File) -> Dynamic

@external(erlang, "file", "close")
fn file_close(file: File) -> Dynamic

@external(erlang, "file", "delete")
fn file_delete(path: String) -> Dynamic
