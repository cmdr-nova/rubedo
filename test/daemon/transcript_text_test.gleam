//// The text index may only narrow a search: every session with a row whose
//// text holds the needle stays a candidate however rows are written,
//// rewritten, indexed, or removed.

import albedo/daemon/conversation
import albedo/daemon/transcript_text
import albedo/harness/runtime
import albedo/harness/sdk/search
import albedo/harness/sdk/session_info
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript_codec
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import gleeunit/should
import sqlight

pub fn the_index_narrows_a_search_without_losing_a_match_test() -> Nil {
  let #(host, ledger) = fixture()
  insert(ledger, "a", 1, "pushed to GIT.KLBR.NET just now")
  insert(ledger, "b", 2, "nothing to see")
  let assert Ok(_) = transcript_text.install(ledger)
  // Rows from before the index wait for it, so every session stays a
  // candidate.
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a"]))
  candidates(ledger, "never said") |> should.equal(Some([]))
  // A needle shorter than a trigram cannot be looked up.
  candidates(ledger, "<3") |> should.equal(None)

  // Rows written later wait until they are indexed. A turn over its byte
  // budget still indexes its newest row, and leaves the rest waiting.
  insert(ledger, "b", 3, "an older git.klbr.net mention")
  insert(ledger, "c", 5, "Café ÜNÏCODE")
  candidates(ledger, "ünï") |> should.equal(Some(["b", "c"]))
  transcript_text.index(ledger, 256, 1) |> should.equal(Ok(1))
  candidates(ledger, "ünï") |> should.equal(Some(["b", "c"]))
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  let assert Ok(_) =
    store.write(ledger, "DELETE FROM transcript WHERE seq=3", [])
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "café ünï") |> should.equal(Some(["c"]))

  // A rewritten row is read again, under any build: the trigger, not the
  // writer, sends it back.
  let assert Ok(_) =
    store.write(ledger, "UPDATE transcript SET payload=? WHERE seq=2", [
      sqlight.blob(transcript_codec.pack(types.User("now git.klbr.net too"))),
    ])
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  candidates(ledger, "nothing to see") |> should.equal(Some([]))

  // A removed row leaves the index, and so does one still waiting for it.
  insert(ledger, "a", 4, "git.klbr.net again")
  let assert Ok(_) =
    store.write(ledger, "DELETE FROM transcript WHERE seq IN (1,4)", [])
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["b"]))
  let assert Ok(left) =
    store.query(ledger, fn(db) {
      store.rows(
        db,
        "SELECT rowid FROM transcript_text WHERE transcript_text MATCH '\"klb\"' UNION ALL SELECT seq FROM transcript_text_pending",
        [],
        decode.field(0, decode.int, decode.success),
      )
    })
  left |> should.equal([2])
  runtime.stop(host)
}

fn fixture() -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  list.each(["a", "b", "c"], fn(session) {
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
          False,
          None,
        ),
      )
  })
  #(host, ledger)
}

fn insert(ledger: store.Store, session: String, seq: Int, text: String) -> Nil {
  let assert Ok(_) =
    store.write(
      ledger,
      "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
      [
        sqlight.int(seq),
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

fn candidates(ledger: store.Store, pattern: String) -> Option(List(String)) {
  let assert Ok(needle) = search.needle(pattern)
  let assert Ok(found) = search.candidates(storage.host(ledger), needle)
  option.map(found, fn(sessions) {
    set.to_list(sessions) |> list.sort(string.compare)
  })
}
