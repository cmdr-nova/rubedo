//// Trace actual BEAM reads and decodes: E2E cannot observe discarded matches,
//// sparse keyset query counts, or how many source and node rows were decoded.

import albedo/harness/sdk/session_info

import albedo/daemon/conversation
import albedo/daemon/transcript_text
import albedo/harness/extensions/agents/sessions
import albedo/harness/extensions/lcm/graph
import albedo/harness/runtime
import albedo/harness/sdk/family
import albedo/harness/sdk/history
import albedo/harness/sdk/search
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/sdk/tool
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleeunit/should
import sqlight

pub type Counts {
  Counts(pages: Int, decoded: Int, sources: Int, nodes: Int, kept: Int)
}

@external(erlang, "albedo_retrieval_test_support", "measure")
fn measure(owner: process.Pid, run: fn() -> a) -> #(a, Counts)

@external(erlang, "albedo@harness@sdk@transcript_codec", "pack")
fn pack(input: types.Input) -> BitArray

fn fixture() -> #(runtime.Runtime, store.Store) {
  // No extensions: this module measures store, search, graph and tool reads
  // directly, so the default install would put 43 extensions' initialisers
  // and schema migrations inside runtime.start's 10s start ack for tables
  // none of the queries touch. The schemas the queries need are created
  // below.
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = graph.initialise(lcm_storage(ledger))
  let assert Ok(_) = family.initialise(storage.host(ledger))
  let assert Ok(_) = transcript_text.install(ledger)
  let _ =
    list.each(["wanted", "other"], fn(session) {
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
        sqlight.blob(pack(types.User(text))),
      ],
    )
  Nil
}

pub fn sparse_scoped_search_advances_by_rows_not_global_sequence_gaps_test() -> Nil {
  let #(host, ledger) = fixture()
  insert(ledger, "other", 1, "needle")
  insert(ledger, "wanted", 200_000, "needle older")
  insert(ledger, "other", 400_000, "needle")
  insert(ledger, "wanted", 600_000, "needle newer")
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.page(storage.host(ledger), "wanted", "needle", 0, 700_000, 0, 20)
    })
  let assert Ok(page) = result
  page.count |> should.equal(2)
  list.map(page.matches, fn(match) { match.seq })
  |> should.equal([200_000, 600_000])
  should.be_true(counts.pages <= 4)
  counts.decoded |> should.equal(2)
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.newest(storage.host(ledger), "wanted", "needle", 1)
    })
  let assert Ok([newest]) = result
  newest.seq |> should.equal(600_000)
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(1)
  runtime.stop(host)
}

pub fn exact_search_count_keeps_only_requested_twenty_matches_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "needle") },
    )
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.page(storage.host(ledger), "wanted", "needle", 0, 3000, 30, 20)
    })
  let assert Ok(page) = result
  page.count |> should.equal(2200)
  list.length(page.matches) |> should.equal(20)
  counts.decoded |> should.equal(2200)
  should.be_true(counts.pages * 20 < 2200)
  counts.kept |> should.equal(20)
  runtime.stop(host)
}

pub fn node_listing_decodes_only_page_and_source_read_stops_after_page_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 300), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "body") },
    )
  let assert Ok(_) =
    graph.save_leaves(
      lcm_storage(ledger),
      "wanted",
      list.map(
        list.index_map(list.repeat(Nil, 45), fn(_, index) { index + 1 }),
        fn(seq) { graph.Leaf(seq, seq, "summary", False, None) },
      ),
    )
  // Positive control: the tracer observes the old full node-read operation.
  let #(all, control) =
    measure(store.owner(ledger), fn() {
      store.query(ledger, fn(db) {
        store.rows(
          db,
          "SELECT id,depth,first_seq,last_seq,summary FROM lcm_compaction_node WHERE session=? ORDER BY id",
          [sqlight.text("wanted")],
          decode.field(0, decode.int, decode.success),
        )
      })
    })
  let assert Ok(all) = all
  list.length(all) |> should.equal(45)
  control.nodes |> should.equal(45)
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      graph.list_page(lcm_storage(ledger), "wanted", 7, 5)
    })
  let assert Ok(page) = page
  page.total |> should.equal(45)
  counts.nodes |> should.equal(7)
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), "wanted")
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      tool.source_page(storage.host(ledger), snapshot, 200, 300, "row", 0, 1)
    })
  let assert Ok(#("[", 1, True)) = page
  should.be_true(counts.sources <= 101)
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      tool.source_page(storage.host(ledger), snapshot, 1, 300, "row", 0, 1)
    })
  let assert Ok(#("[", 1, True)) = page
  should.be_true(counts.sources > 0 && counts.sources < 300)
  runtime.stop(host)
}

pub fn session_search_stops_once_the_page_is_full_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each([#("wanted", 2), #("other", 1)], fn(pair) {
      let assert Ok(_) =
        store.write(ledger, "UPDATE sessions SET activity_seq=? WHERE id=?", [
          sqlight.int(pair.1),
          sqlight.text(pair.0),
        ])
    })
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) {
        insert(ledger, "other", seq, "needle")
        insert(ledger, "wanted", seq + 2200, "needle")
      },
    )
  let found = fn(offset) {
    measure(store.owner(ledger), fn() {
      sessions.find(
        storage.host(ledger),
        "caller",
        "NEEDLE",
        "",
        False,
        False,
        offset,
        1,
      )
    })
  }
  let #(result, counts) = found(0)
  let assert Ok([sessions.Found(info, hits)]) = result
  info.id |> should.equal("wanted")
  list.map(hits, fn(hit) { hit.seq }) |> should.equal([4400, 4399, 4398])
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(3)
  let #(result, counts) = found(1)
  let assert Ok([sessions.Found(info, hits)]) = result
  info.id |> should.equal("other")
  list.map(hits, fn(hit) { hit.seq }) |> should.equal([2200, 2199, 2198])
  counts.pages |> should.equal(2)
  counts.decoded |> should.equal(6)
  runtime.stop(host)
}

pub fn an_indexed_search_reads_only_sessions_that_may_match_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "chatter") },
    )
  insert(ledger, "other", 2201, "pushed to git.klbr.net")
  let found = fn() {
    measure(store.owner(ledger), fn() {
      sessions.find(
        storage.host(ledger),
        "caller",
        "git.klbr.net",
        "",
        False,
        False,
        0,
        5,
      )
    })
  }
  // Unindexed rows are read as before: both sessions, the busy one in two
  // pages.
  let #(result, counts) = found()
  let assert Ok([sessions.Found(info, [hit])]) = result
  #(info.id, hit.seq) |> should.equal(#("other", 2201))
  counts.pages |> should.equal(3)
  transcript_text.drain(ledger, fn() { True })
  let #(result, counts) = found()
  let assert Ok([sessions.Found(info, [hit])]) = result
  #(info.id, hit.seq) |> should.equal(#("other", 2201))
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(1)
  runtime.stop(host)
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}
