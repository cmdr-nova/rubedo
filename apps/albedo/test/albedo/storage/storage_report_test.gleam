//// The storage reports count stored bytes. The daemon's report
//// (`storage_report`) and the offline one (`storage_cli`) read the same
//// columns through different SQL, so a defect in either shows up as a
//// session or the image store reported smaller or larger than it is. Both
//// projections run on a plain SQLite connection, so no daemon is needed.

import albedo/storage/storage_cli
import albedo/storage/storage_report
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/string
import sqlight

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
