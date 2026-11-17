//// Payload decode counts are a performance invariant invisible to HTTP E2E.
//// A long archived prefix must not be decoded by an ordinary preparation.

import albedo/daemon/family as core_family
import albedo/harness/sdk/session_info

import albedo/daemon/conversation
import albedo/harness/extensions
import albedo/harness/extensions/lcm/core as lcm
import albedo/harness/extensions/lcm/extension as lcm_extension
import albedo/harness/extensions/lcm/graph
import albedo/harness/extensions/lcm/memory
import albedo/harness/runtime
import albedo/harness/sdk/compaction
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo_model as types
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

@external(erlang, "albedo_lcm_preparation_test_support", "count_decodes")
fn count_decodes(owner: process.Pid, run: fn() -> a) -> #(a, Int)

pub fn below_trigger_and_stored_prior_do_not_decode_archived_payloads_test() -> Nil {
  let installed = [
    memory.extension(),
    lcm_extension.configured_extension(lcm.Config(Some(2000), Some(90), 1)),
  ]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, ["lcm-memory", "coding-lcm"]),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "preparation",
        "test",
        "/tmp",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
      ),
    )
  let archived =
    list.repeat(Nil, 400)
    |> list.flat_map(fn(_) {
      [types.User("archived user"), types.Assistant("archived answer")]
    })
  let inputs =
    list.append(archived, [types.User("latest"), types.Assistant("tail")])
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "preparation",
      inputs,
      session_info.Idle,
      Some("provider"),
    )
  let assert Ok(rows) = conversation.load_sources(ledger, "preparation")
  let assert [first, ..] = rows
  let assert Ok(last) = list.last(list.take(rows, 800))
  let assert Ok(_) =
    graph.save_leaves(lcm_storage(ledger), "preparation", [
      graph.Leaf(
        first.source.seq,
        last.source.seq,
        "archived prefix",
        False,
        None,
      ),
    ])
  let #(control, positive_decodes) =
    count_decodes(store.owner(ledger), fn() {
      conversation.load_sources(ledger, "preparation")
    })
  let assert Ok(_) = control
  should.be_true(positive_decodes >= 802)
  let assert Ok(session) = runtime.open_session(host, "preparation", "/tmp")
  let #(prepared, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.prepare_history_with(
        host,
        runtime.prepared(session),
        "model",
        "",
        fn(_) { panic as "below-trigger preparation must not summarize" },
        inputs,
      )
    })
  let assert Ok([
    types.User(summary),
    types.User("latest"),
    types.Assistant("tail"),
  ]) = prepared
  should.be_true(string.contains(summary, "archived prefix"))
  // Only the two rows after the summary, which the request shows as the
  // provider reads them; the archived prefix is never decoded.
  decodes |> should.equal(2)
  let #(prior, decodes) =
    count_decodes(store.owner(ledger), fn() {
      lcm.stored_prior(
        lcm_storage(ledger),
        "preparation",
        compaction.unprojected,
        inputs,
      )
    })
  let assert Ok(_) = prior
  decodes |> should.equal(2)
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "preparation",
      [types.User("next")],
      session_info.Idle,
      Some("provider"),
    )
  let next = list.append(inputs, [types.User("next")])
  let #(failed, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.compact_history_scoped(
        host,
        runtime.prepared(session),
        "model",
        "model",
        None,
        "",
        fn(_) { Error(compaction.Failed("summary unavailable")) },
        next,
      )
    })
  failed |> should.equal(Error("compaction coding-lcm: summary unavailable"))
  // Only the uncovered rows, the newest turn included to size the tail.
  decodes |> should.equal(3)
  graph.last_seq(lcm_storage(ledger), "preparation")
  |> should.equal(Ok(last.source.seq))
  let #(compacted, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.compact_history_scoped(
        host,
        runtime.prepared(session),
        "model",
        "model",
        None,
        "",
        fn(_) { Ok(compaction.Summary("short", False, None)) },
        next,
      )
    })
  let assert Ok(_) = compacted
  // The same three rows, then the two the new leaf leaves uncovered, read
  // once as the request shows them to size any relief.
  decodes |> should.equal(5)
  graph.last_seq(lcm_storage(ledger), "preparation")
  |> should.equal(Ok(last.source.seq + 2))
  runtime.stop(host)
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}
