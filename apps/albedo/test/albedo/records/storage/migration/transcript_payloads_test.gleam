//// Compressing saved transcript rows. A defect here rewrites rows nobody
//// asked it to, changes what a row says or how large readers think it is,
//// hides an image row from the scans that look for its tag, sends every row
//// back to the text index, reports rewrites that never happened, or loses its
//// place when it is interrupted.

import albedo/generated/sql/records/storage/transcript/trace_rows_sql
import albedo/generated/sql/records/storage/transcript/transcript_payloads_sql
import albedo/records/history/conversation
import albedo/records/storage/transcript/compression
import albedo/records/storage/transcript/transcript_text
import albedo/runtime
import albedo/support/store_fixture
import albedo/support/stored_rows
import albedo_model as types
import albedo_property/poll
import albedo_sdk/search
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight

const session = "history"

pub fn saved_rows_shrink_and_read_the_same_test() -> Nil {
  let #(host, ledger) = fixture()
  let prose = string.repeat("The kettle clicked TWICE, then stopped. ", 60)
  let rows = [
    transcript_codec.pack(types.User("short")),
    transcript_codec.pack(types.User(prose)),
    transcript_codec.pack(types.ToolOutput("call", prose, [])),
    // Text that only mentions a tag is still a row the image scans return.
    transcript_codec.pack(types.User(prose <> "stored_data")),
    transcript_codec.pack(types.UserImage(prose, [picture()])),
    // A row nothing can decode keeps its exact bytes for healing.
    bit_array.concat(list.repeat(<<"not a term ":utf8>>, 100)),
  ]
  list.each(rows, insert(ledger, _))
  transcript_text.drain(ledger, fn() { True })
  let before = observed(ledger)
  let raw_lengths = list.map(rows, bit_array.byte_size)

  stored_rows.compress_old(ledger)
  assert saved(ledger)
    |> list.map(fn(row) { row.1 != None })
    == [False, True, True, False, False, True]
  assert list.map(saved(ledger), fn(row) { transcript_codec.stored_row(row.0) })
    == list.map(rows, Ok)
  let assert Ok(sizes) =
    store.reading(ledger, trace_rows_sql.sizes(
      db: _,
      session:,
      after: 0,
      upper: 100,
      limit: 100,
    ))
  assert list.map(sizes, fn(row) { row.bytes }) == raw_lengths
  assert observed(ledger) == before
  let assert Ok(compression.Compressed(saved)) = compression.state(ledger)
  assert saved > 0
  runtime.stop(host)
}

pub fn a_failed_run_keeps_its_pages_and_goes_on_when_asked_test() -> Nil {
  let #(host, ledger) = fixture()
  let row = transcript_codec.pack(types.User(string.repeat("again ", 200)))
  copy_to(ledger, row, 1100)
  transcript_text.drain(ledger, fn() { True })
  let before = observed(ledger)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER stop BEFORE UPDATE OF raw_bytes ON transcript WHEN OLD.seq=1000 BEGIN SELECT RAISE(ABORT,'stopped'); END",
      [],
    )
  let assert Ok(Nil) = compression.prepare(ledger)
  let assert Ok(_) = compression.choose(ledger, compression.Compress)
  let worker = process.spawn_unlinked(fn() { compression.work(ledger, "") })
  let done = process.monitor(worker)
  let assert compression.Failed(_, percent, "stopped") =
    awaited(ledger, fn(state) {
      case state {
        compression.Failed(..) -> True
        _ -> False
      }
    })
  assert percent > 0
  let compressed = fn() { list.count(saved(ledger), fn(row) { row.1 != None }) }
  assert compressed() == 512

  let assert Ok(Nil) = store_fixture.write(ledger, "DROP TRIGGER stop", [])
  assert observed(ledger) == before
  let assert Ok(compression.Running(..)) =
    compression.choose(ledger, compression.Compress)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(done, fn(down) { down })
    |> process.selector_receive(within: 20_000)
  let assert Ok(compression.Compressed(_)) = compression.state(ledger)
  assert compressed() == 1100
  assert observed(ledger) == before
  runtime.stop(host)
}

/// Startup only notes that there are old rows. They stay byte for byte until
/// someone asks, while rows written meanwhile are compressed.
pub fn old_rows_are_left_alone_until_someone_asks_test() -> Nil {
  let #(host, ledger) = fixture()
  let prose = string.repeat("The kettle clicked TWICE, then stopped. ", 60)
  let old = transcript_codec.pack(types.User(prose))
  // Enough of them to be worth a question.
  let count = compression.worth_asking_bytes / bit_array.byte_size(old) + 1
  copy_to(ledger, old, count)
  assert compression.state(ledger) |> result.is_error

  let assert Ok(Nil) = compression.prepare(ledger)
  assert compression.state(ledger) == Ok(compression.Settled)
  let worker = process.spawn_unlinked(fn() { compression.work(ledger, "") })
  let asked = awaited(ledger, fn(state) { state != compression.Settled })
  assert asked == compression.Undecided(count * bit_array.byte_size(old))

  let untouched = fn() {
    list.all(list.take(saved(ledger), count), fn(row) { row == #(old, None) })
  }
  assert untouched()
  let assert Ok(compression.Kept(_)) =
    compression.choose(ledger, compression.Keep)
  let assert Ok(_) =
    conversation.commit(ledger, session, [types.User(prose)], session_info.Idle)
  assert untouched()
  let assert Ok(#(_, Some(_))) = list.last(saved(ledger))
  // A restart neither asks again nor forgets the answer.
  let assert Ok(Nil) = compression.prepare(ledger)
  let assert Ok(compression.Kept(_)) = compression.state(ledger)
  process.kill(worker)
  runtime.stop(host)
}

pub fn a_home_with_little_to_gain_is_not_asked_about_test() -> Nil {
  let #(host, ledger) = fixture()
  let row = transcript_codec.pack(types.User(string.repeat("again ", 200)))
  copy_to(ledger, row, 10)
  let assert Ok(Nil) = compression.prepare(ledger)
  let worker = process.spawn_unlinked(fn() { compression.work(ledger, "") })
  let state = awaited(ledger, fn(state) { state != compression.Settled })
  assert state == compression.Kept(10 * bit_array.byte_size(row))
  process.kill(worker)
  runtime.stop(host)
}

/// A session can rewrite a row between the worker's read and its write.
pub fn a_row_changed_since_it_was_read_is_not_overwritten_test() -> Nil {
  let #(host, ledger) = fixture()
  let row = fn(word) {
    transcript_codec.pack(types.User(string.repeat(word, 200)))
  }
  insert(ledger, row("later "))
  let packed = transcript_codec.store(row("early "))
  let assert Ok(Nil) =
    store.writing(ledger, transcript_payloads_sql.repack_rows(
      db: _,
      packed: packed.payload,
      read: row("early "),
      rows: json.to_string(
        json.preprocessed_array([
          json.array(
            [
              1,
              bit_array.byte_size(row("early ")),
              1,
              bit_array.byte_size(packed.payload),
              1,
              bit_array.byte_size(row("early ")),
            ],
            json.int,
          ),
        ]),
      ),
    ))
  assert saved(ledger) == [#(row("later "), None)]
  runtime.stop(host)
}

fn awaited(
  ledger: store.Store,
  reached: fn(compression.State) -> Bool,
) -> compression.State {
  let read = fn() {
    let assert Ok(state) = compression.state(ledger)
    state
  }
  let state = poll.settle(10_000, 5, read, reached)
  assert reached(state)
  state
}

/// `count` rows that all hold `row`.
fn copy_to(ledger: store.Store, row: BitArray, count: Int) -> Nil {
  insert(ledger, row)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i+1 FROM n WHERE i<?)
       INSERT INTO transcript(seq,session,payload,row_class)
       SELECT i,session,payload,row_class FROM n JOIN transcript ON seq=1",
      [sqlight.int(count)],
    )
  Nil
}

/// What compression must leave alone: the table's triggers, the rows waiting
/// for the text index, the recorded rewrites, and what a search finds.
fn observed(
  ledger: store.Store,
) -> #(List(String), List(Int), List(Int), List(#(Int, String))) {
  let assert Ok(triggers) =
    store_fixture.read(
      ledger,
      "SELECT sql FROM sqlite_schema WHERE type='trigger' AND tbl_name='transcript' ORDER BY name",
      [],
      decode.field(0, decode.string, decode.success),
    )
  let numbers = fn(sql) {
    let assert Ok(found) =
      store_fixture.read(
        ledger,
        sql,
        [],
        decode.field(0, decode.int, decode.success),
      )
    found
  }
  // "ck" is too short for the index, so the scan reads the rows themselves.
  let found =
    list.flat_map(["kettle clicked twice", "ck", "again"], fn(needle) {
      let assert Ok(page) =
        search.page(storage.host(ledger), session, needle, 0, 1000, 0, 1000)
      assert page.count == list.length(page.matches)
      list.map(page.matches, fn(match) { #(match.seq, match.text) })
    })
  #(
    triggers,
    numbers("SELECT seq FROM transcript_text_pending ORDER BY seq"),
    numbers("SELECT id FROM transcript_rewrites ORDER BY id"),
    found,
  )
}

fn saved(ledger: store.Store) -> List(#(BitArray, option.Option(Int))) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT payload,raw_bytes FROM transcript ORDER BY seq",
      [],
      {
        use payload <- decode.field(0, decode.bit_array)
        use raw_bytes <- decode.field(1, decode.optional(decode.int))
        decode.success(#(payload, raw_bytes))
      },
    )
  rows
}

fn insert(ledger: store.Store, payload: BitArray) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(session,payload,row_class) VALUES(?,?,'user')",
      [sqlight.text(session), sqlight.blob(payload)],
    )
  Nil
}

fn picture() -> types.Image {
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      string.repeat("ab", 32),
      4,
      fn() { Error(Nil) },
      1,
      1,
      3,
    )
  image
}

fn fixture() -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session,
        "fixture",
        "/tmp",
        "fixture",
        "fixture",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  #(host, ledger)
}
