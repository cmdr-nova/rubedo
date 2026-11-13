//// A replayed host call must never run twice, and only a call an earlier
//// daemon started without answering may come back as "outcome unknown". The
//// replay that reaches this ledger needs a daemon restart between a call and
//// its acknowledgement, which E2E cannot place; the ledger is driven here.

import albedo/daemon/store
import albedo/harness/extensions/python/link
import gleam/option
import gleeunit/should

fn recorded() -> #(store.Store, link.Record) {
  let assert Ok(ledger) = store.start(":memory:", "")
  let record =
    link.Record(
      session: "s",
      kernel: "k1",
      token: "t",
      run_dir: "/nowhere",
      cwd: "/tmp",
      modules: "[]",
      out_seq: 0,
      owned: "{}",
    )
  let assert Ok(_) = link.create(ledger, record)
  #(ledger, record)
}

pub fn a_replayed_call_is_answered_not_run_again_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c1") |> should.equal(link.Fresh)
  let assert Ok(_) =
    link.reply(ledger, record, "c1", 1, "{\"type\":\"reply\"}", 0)
  // The kernel never saw our ack and sends the call again: its reply is
  // already on the way through the outbox.
  link.call(ledger, record, "c1") |> should.equal(link.Answered)
  link.pending(ledger, record) |> should.equal([#(1, "{\"type\":\"reply\"}")])
  // Once the kernel has the reply, the call and its frame are gone.
  let assert Ok(_) = link.ack(ledger, record, 1)
  link.pending(ledger, record) |> should.equal([])
  store.close(ledger)
}

pub fn a_call_an_earlier_daemon_never_answered_is_unknown_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c1") |> should.equal(link.Fresh)
  // The daemon restarted before answering: a replay must not run it again.
  link.call(ledger, record, "c1") |> should.equal(link.Unknown)
  store.close(ledger)
}

pub fn a_restarted_daemon_resends_and_keeps_counting_test() -> Nil {
  let #(ledger, record) = recorded()
  let assert Ok(_) =
    link.persist(ledger, record, 1, "{\"a\":1}", 0, option.None)
  // The kernel's ack of frame 1 is applied with the next saved frame.
  let assert Ok(_) =
    link.persist(ledger, record, 2, "{\"a\":2}", 1, option.None)
  let assert Ok(found) = link.find(ledger, "s") |> option.to_result(Nil)
  found.out_seq |> should.equal(2)
  link.pending(ledger, found) |> should.equal([#(2, "{\"a\":2}")])
  let assert Ok(_) = link.forget(ledger, found)
  link.find(ledger, "s") |> should.equal(option.None)
  store.close(ledger)
}

pub fn the_jobs_of_a_kernel_found_gone_are_named_until_the_next_one_boots_test() -> Nil {
  let #(ledger, record) = recorded()
  // Two awaited jobs (one with no command) and a service, as the port owner
  // records them; only what a model waits on is reported, by id.
  let owned =
    "{\"pid\":1,\"groups\":{\"b\":{\"command\":\"sleep 5\",\"service\":false},"
    <> "\"a\":{\"command\":null,\"service\":false},"
    <> "\"s\":{\"command\":\"serve\",\"service\":true}}}"
  link.lose_with_reason(
    ledger,
    link.Record(..record, owned: owned),
    option.Some("received SIGTERM"),
  )
  link.lost(ledger, "s") |> should.equal([#("a", ""), #("b", "sleep 5")])
  link.lost_with_reason(ledger, "s")
  |> should.equal(#(
    [#("a", ""), #("b", "sleep 5")],
    option.Some("received SIGTERM"),
  ))
  link.lost(ledger, "other") |> should.equal([])
  // A kernel that booted has taken the report with its own record.
  let assert Ok(_) = link.create(ledger, link.Record(..record, kernel: "k2"))
  link.lost(ledger, "s") |> should.equal([])
  store.close(ledger)
}

@external(erlang, "albedo_kernel_link_persistence_support", "failed_claim_does_not_execute_host_call")
fn failed_claim_does_not_execute_host_call() -> Nil

@external(erlang, "albedo_kernel_link_persistence_support", "failed_reply_persistence_does_not_advance_out_or_rerun_effect")
fn failed_reply_persistence_does_not_advance_out_or_rerun_effect() -> Nil

@external(erlang, "albedo_kernel_link_persistence_support", "failed_execute_persistence_returns_error_without_advancing_out")
fn failed_execute_persistence_returns_error_without_advancing_out() -> Nil

pub fn failed_claim_and_persistence_return_unavailable_or_error_test() -> Nil {
  let #(ledger, record) = recorded()
  let bound = link.bind(ledger, record)
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      let _ =
        store.exec(
          db,
          "CREATE TRIGGER fail_calls BEFORE INSERT ON kernel_calls BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
        )
      store.exec(
        db,
        "CREATE TRIGGER fail_outbox BEFORE INSERT ON kernel_outbox BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
      )
    })
  link.call(ledger, record, "c1") |> should.equal(link.Unavailable)
  bound.call("c1") |> should.equal(link.Unavailable)
  let assert Error(_) = bound.persist(1, "{}", 0, option.None)
  let assert Error(_) = bound.reply("c1", 1, "{}", 0)
  store.close(ledger)
}

pub fn failed_claim_does_not_execute_host_call_test() -> Nil {
  failed_claim_does_not_execute_host_call()
}

pub fn failed_reply_persistence_does_not_advance_out_or_rerun_effect_test() -> Nil {
  failed_reply_persistence_does_not_advance_out_or_rerun_effect()
}

pub fn failed_execute_persistence_returns_error_without_advancing_out_test() -> Nil {
  failed_execute_persistence_returns_error_without_advancing_out()
}
