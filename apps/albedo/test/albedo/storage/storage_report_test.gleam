//// The storage reports count stored bytes. The daemon's report
//// (`storage_report`) and the offline one (`storage_cli`) read the same
//// columns through different SQL, so a defect in either shows up as a
//// session or the image store reported smaller or larger than it is. Both
//// projections run on a plain SQLite connection, so no daemon is needed.

import albedo/storage/storage_cli
import albedo/storage/storage_report
import albedo_property
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}
import sqlight

/// One stored value: TEXT or BLOB, both as their bytes.
type Value {
  Text(String)
  Blob(BitArray)
}

/// A row in one of the counted tables, for a session id that may or may not
/// have a session row.
type Row {
  Transcript(session: String, payload: Value)
  Prompt(session: String, kind: String, context: Value)
  Trace(session: String, payload: Value)
  Image(data: Value)
}

/// Each session's bytes are its pinned prompt, transcript payloads and fork
/// traces; the image store is every image's bytes. Rows of sessions without
/// a session row, and unpinned prompts, count nowhere.
pub fn reports_count_every_stored_byte_test() -> Nil {
  use #(sessions, rows) <- albedo_property.run(
    150,
    qcheck.tuple2(
      qcheck.generic_list(one_of(["a", "b", "c"]), qcheck.bounded_int(0, 3)),
      qcheck.generic_list(row(), qcheck.bounded_int(0, 12)),
    ),
  )
  let sessions = list.unique(sessions) |> list.sort(string.compare)
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) = sqlight.exec(schema, db)
  list.each(sessions, fn(id) {
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO sessions VALUES(?, '', 't', '/w', NULL, NULL)",
        db,
        [sqlight.text(id)],
        decode.success(Nil),
      )
  })
  list.each(rows, insert(db, _))
  let expected_sessions =
    list.map(sessions, fn(id) {
      #(
        id,
        list.fold(rows, 0, fn(total, row) {
          case row {
            Transcript(session:, payload:) if session == id ->
              total + size(payload)
            Prompt(session:, kind: "pinned", context:) if session == id ->
              total + size(context)
            Trace(session:, payload:) if session == id -> total + size(payload)
            _ -> total
          }
        }),
      )
    })
  let expected_images =
    list.fold(rows, 0, fn(total, row) {
      case row {
        Image(data:) -> total + size(data)
        _ -> total
      }
    })
  let assert Ok(online) = storage_report.projection(db)
  assert list.map(online.sessions, fn(s) { #(s.id, s.bytes) })
    == expected_sessions
  assert online.images == expected_images
  assert offline(db) == #(expected_sessions, expected_images)
}

const schema =
  "CREATE TABLE sessions(id TEXT, name TEXT, title TEXT, cwd TEXT, created_at INTEGER, activity_at INTEGER);
  CREATE TABLE transcript(session TEXT, payload BLOB);
  CREATE TABLE session_prompts(session TEXT, kind TEXT, context TEXT);
  CREATE TABLE transcript_traces(session TEXT, cell_id TEXT, payload BLOB);
  CREATE TABLE images(data BLOB);"

fn insert(db: sqlight.Connection, row: Row) -> Nil {
  let #(sql, arguments) = case row {
    Transcript(session:, payload:) -> #("INSERT INTO transcript VALUES(?, ?)", [
      sqlight.text(session),
      value(payload),
    ])
    Prompt(session:, kind:, context:) -> #(
      "INSERT INTO session_prompts VALUES(?, ?, ?)",
      [sqlight.text(session), sqlight.text(kind), value(context)],
    )
    Trace(session:, payload:) -> #(
      "INSERT INTO transcript_traces VALUES(?, 'cell', ?)",
      [sqlight.text(session), value(payload)],
    )
    Image(data:) -> #("INSERT INTO images VALUES(?)", [value(data)])
  }
  let assert Ok(_) = sqlight.query(sql, db, arguments, decode.success(Nil))
  Nil
}

fn value(value: Value) -> sqlight.Value {
  case value {
    Text(text) -> sqlight.text(text)
    Blob(bytes) -> sqlight.blob(bytes)
  }
}

fn size(value: Value) -> Int {
  case value {
    Text(text) -> bit_array.byte_size(bit_array.from_string(text))
    Blob(bytes) -> bit_array.byte_size(bytes)
  }
}

fn row() -> Generator(Row) {
  // "d" has rows but never a session row.
  let session = one_of(["a", "b", "c", "d"])
  qcheck.from_generators(qcheck.map2(session, stored(), Transcript), [
    qcheck.map3(session, one_of(["pinned", "turn"]), stored(), Prompt),
    qcheck.map2(session, stored(), Trace),
    qcheck.map(stored(), Image),
  ])
}

/// Short values whose characters are 1 to 4 bytes long.
fn stored() -> Generator(Value) {
  let text =
    qcheck.generic_string(
      qcheck.codepoint_from_strings("a", ["é", "€", "🐈", "\n"]),
      qcheck.bounded_int(0, 6),
    )
  qcheck.from_generators(qcheck.map(text, Text), [
    qcheck.map(text, fn(text) { Blob(bit_array.from_string(text)) }),
  ])
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// SQLite's `length` counts characters of a TEXT value. Legacy image rows
/// and transcript payloads may be TEXT, and their bytes are what the disk
/// holds.
pub fn text_values_count_their_utf8_bytes_test() -> Nil {
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT, name TEXT, title TEXT, cwd TEXT, created_at INTEGER, activity_at INTEGER);
       CREATE TABLE transcript(session TEXT, payload BLOB);
       CREATE TABLE session_prompts(session TEXT, kind TEXT, context TEXT);
       CREATE TABLE images(data BLOB);
       INSERT INTO sessions VALUES('s', '', 't', '/w', NULL, NULL);
       INSERT INTO transcript VALUES('s', 'é🐈');
       INSERT INTO session_prompts VALUES('s', 'pinned', 'ü');
       INSERT INTO images VALUES('é🐈');",
      db,
    )
  let assert Ok(online) = storage_report.projection(db)
  let assert [session] = online.sessions
  // 'é🐈' is 6 bytes and 'ü' is 2.
  assert session.bytes == 8
  assert online.images == 6
  assert offline(db) == #([#("s", 8)], 6)
}

/// The offline report's sessions and image bytes.
fn offline(db: sqlight.Connection) -> #(List(#(String, Int)), Int) {
  let assert Ok(report) = storage_cli.projection(db)
  let assert Ok(read) =
    json.parse(json.to_string(report), {
      use sessions <- decode.field(
        "sessions",
        decode.list({
          use id <- decode.field("id", decode.string)
          use bytes <- decode.field("bytes", decode.int)
          decode.success(#(id, bytes))
        }),
      )
      use images <- decode.field("images", decode.int)
      decode.success(#(sessions, images))
    })
  #(list.sort(read.0, fn(a, b) { string.compare(a.0, b.0) }), read.1)
}
