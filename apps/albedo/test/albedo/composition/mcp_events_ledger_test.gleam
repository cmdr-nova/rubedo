//// Poll histories run through the real store and inbox, including reopening
//// the database. The model keeps delivered IDs and a pending gap warning.
//// Separate properties exercise removal/transfer races, reservation limits,
//// bounded history and rollback when inbox delivery cannot commit.

import albedo/generated/sql/composition/selection_sql
import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/transfer/transfers
import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/events_ledger as ledger
import albedo_ext_mcp/events_wire
import albedo_model
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import qcheck
import sqlight

const session = "events-session"

fn numbers(count: Int) -> List(Int) {
  int.range(from: 1, to: count + 1, with: [], run: fn(values, n) {
    [n, ..values]
  })
  |> list.reverse
}

fn open(path: String) -> #(store.Store, storage.Storage) {
  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(path, core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  #(db, scope)
}

/// The check the MCP extension supplies to `accept`.
fn deliverable(scope: storage.Storage) -> ledger.Deliverable {
  fn(connection, session) {
    selection.deliverable_in(scope, connection, session, "mcp")
  }
}

fn create_session(db: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        id,
        "events",
        "/tmp",
        "scripted",
        "m",
        albedo_model.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

fn batch(
  events: List(events_wire.Occurrence),
  cursor: String,
  gap: Bool,
) -> events_wire.Batch {
  events_wire.Batch(events, Some(cursor), gap, False, 10_000)
}

fn occurrence(id: String) -> events_wire.Occurrence {
  events_wire.Occurrence(
    id,
    "changed",
    "2026-11-25T12:00:00Z",
    dynamic.properties([]),
  )
}

fn subscribe(
  scope: storage.Storage,
  owner: String,
  server: String,
  arguments: String,
  limits: ledger.Limits,
) -> Result(ledger.Subscription, String) {
  ledger.create(
    scope,
    owner,
    server,
    "fingerprint",
    "changed",
    arguments,
    None,
    batch([], "start", False),
    limits,
  )
}

fn current(scope: storage.Storage) -> ledger.Subscription {
  let assert Ok([sub]) = ledger.list(scope, session)
  sub
}

fn bodies(db: store.Store) -> List(#(List(String), Bool)) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT body,kind,deliver,sender_name FROM mail WHERE recipient=? ORDER BY position",
      [sqlight.text(session)],
      {
        use body <- decode.field(0, decode.string)
        use kind <- decode.field(1, decode.string)
        use delivery <- decode.field(2, decode.string)
        use sender <- decode.field(3, decode.string)
        decode.success(#(body, kind, delivery, sender))
      },
    )
  list.map(rows, fn(row) {
    assert row.1 == "event"
    assert row.2 == "wait"
    assert row.3 == "mcp:server"
    let lines = string.split(row.0, "\n")
    let assert Ok(payload) = list.last(lines)
    let assert Ok(ids) =
      json.parse(
        payload,
        decode.list(decode.field("eventId", decode.string, decode.success)),
      )
    #(ids, string.contains(row.0, "Warning:"))
  })
}

type Op {
  Poll(ids: List(Int), gap: Bool)
  Restart
}

type Model {
  Model(
    seen: Set(String),
    gap: Bool,
    cursor: String,
    bodies: List(#(List(String), Bool)),
  )
}

pub fn polls_replay_once_and_keep_cursor_and_gap_across_restart_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let poll =
    qcheck.map2(
      qcheck.generic_list(qcheck.bounded_int(0, 6), qcheck.bounded_int(0, 8)),
      qcheck.bool(),
      Poll,
    )
  use history <- albedo_property.run(
    50,
    albedo_property.sequence(
      [
        #(8, poll),
        #(1, qcheck.return(Restart)),
      ],
      1,
      20,
    ),
  )
  let path = scratch.database()
  let #(db, scope) = open(path)
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let #(db, _, _) =
    list.fold(
      history,
      #(db, scope, Model(set.new(), False, "start", [])),
      fn(state, op) {
        let #(db, scope, model) = state
        let #(db, scope, model) = case op {
          Restart -> {
            assert store.close(db) == Ok(Nil)
            let #(db, scope) = open(path)
            #(db, scope, model)
          }
          Poll(ids, gap) -> {
            let ids = list.map(ids, int.to_string)
            let fresh =
              list.unique(ids)
              |> list.filter(fn(id) { !set.contains(model.seen, id) })
            let cursor = model.cursor <> "."
            let assert Ok(_) =
              ledger.accept(
                scope,
                inbox.extension_inbox(),
                deliverable(scope),
                current(scope),
                batch(list.map(ids, occurrence), cursor, gap),
              )
            let warning = gap || model.gap
            let posted = case fresh {
              [] -> model.bodies
              _ -> list.append(model.bodies, [#(fresh, warning)])
            }
            #(
              db,
              scope,
              Model(
                set.union(model.seen, set.from_list(ids)),
                warning && fresh == [],
                cursor,
                posted,
              ),
            )
          }
        }
        assert current(scope).cursor == Some(model.cursor)
        assert current(scope).truncated == model.gap
        assert bodies(db) == model.bodies
        #(db, scope, model)
      },
    )
  assert store.close(db) == Ok(Nil)
  scratch.remove_database(path)
}

/// Checking only durable history permits duplicate IDs within one batch.
/// The minimal counterexample also pins the empty poll's gap warning.
pub fn repeated_ids_in_one_batch_and_empty_gap_do_not_duplicate_or_wake_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([], "gap", True),
    )
  assert bodies(db) == []
  assert current(scope).truncated
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([occurrence("a"), occurrence("a")], "next", False),
    )
  assert bodies(db) == [#(["a"], True)]
  assert !current(scope).truncated
  assert store.close(db) == Ok(Nil)
}

pub fn removed_moved_importing_and_stale_polls_cannot_post_test() -> Nil {
  use mode <- albedo_property.run(20, qcheck.bounded_int(0, 3))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) = case mode {
    0 -> ledger.remove(scope, session, sub.id) |> result.replace(Nil)
    1 ->
      store_fixture.write(
        db,
        "UPDATE sessions SET moved='elsewhere' WHERE id=?",
        [sqlight.text(session)],
      )
    2 ->
      store_fixture.write(
        db,
        "UPDATE sessions SET stage='importing' WHERE id=?",
        [sqlight.text(session)],
      )
    _ ->
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        sub,
        batch([], "advanced", False),
      )
  }
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    sub,
    batch([occurrence("a")], "bad", False),
  ))
  assert bodies(db) == []
  case mode {
    0 -> {
      assert ledger.list(scope, session) == Ok([])
    }
    3 -> {
      assert current(scope).cursor == Some("advanced")
    }
    _ -> {
      assert current(scope).cursor == Some("start")
    }
  }
  assert store.close(db) == Ok(Nil)
}

/// Regression: with MCP off by default and one session opted in, a disable
/// that commits after the manager chose to poll used to let the ledger post
/// the batch and advance the cursor. The ledger now checks the session's
/// selection in the transaction that would post.
pub fn a_session_that_revoked_its_opt_in_takes_no_batch_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  create_session(db, session)
  let assert Ok(_) =
    store.writing(db, fn(conn) {
      use _ <- result.try(extension_sql.create_session_extensions(db: conn))
      selection_sql.set_extension_enabled(
        db: conn,
        session:,
        name: "mcp",
        enabled: 1,
      )
    })
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store.writing(db, selection_sql.set_extension_enabled(
      db: _,
      session:,
      name: "mcp",
      enabled: 0,
    ))
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "after-revoke", False),
    )
  assert bodies(db) == []
  assert current(scope).cursor == Some("start")
  assert store.close(db) == Ok(Nil)
}

pub fn limits_reserve_paused_entries_and_repeated_create_is_idempotent_test() -> Nil {
  use per_session <- albedo_property.run(12, qcheck.bounded_int(1, 4))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  create_session(db, "second")
  let limits = ledger.Limits(per_session, per_session + 1)
  list.each(numbers(per_session), fn(n) {
    let arguments = "{\"id\":" <> int.to_string(n) <> "}"
    let assert Ok(sub) = subscribe(scope, session, "server", arguments, limits)
    assert subscribe(scope, session, "server", arguments, limits) == Ok(sub)
    let assert Ok(_) = ledger.fail(scope, sub, client.Invalid("paused"))
  })
  assert result.is_error(subscribe(scope, session, "server", "{}", limits))
  let assert Ok(_) = subscribe(scope, "second", "server", "{}", limits)
  assert result.is_error(subscribe(
    scope,
    "second",
    "server",
    "{\"new\":1}",
    limits,
  ))
  // The paused entries are never due; the new one is, once its wait passes.
  assert ledger.due_pairs(scope, 0) == Ok([])
  assert ledger.due_pairs(scope, albedo_clock.system_ms() + 60_000)
    == Ok([#("second", "server")])
  assert ledger.polling(scope, session, "server") == Ok([])
  assert store.close(db) == Ok(Nil)
}

pub fn failed_cursor_write_rolls_back_the_new_inbox_letter_test() -> Nil {
  use id <- albedo_property.run(10, qcheck.bounded_int(1, 100))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store_fixture.write(
      db,
      "CREATE TRIGGER refuse_event_advance BEFORE UPDATE ON mcp_event_subscriptions BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
      [],
    )
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    sub,
    batch([occurrence(int.to_string(id))], "next", True),
  ))
  assert current(scope) == sub
  assert bodies(db) == []
  let assert Ok(_) =
    store_fixture.write(db, "DROP TRIGGER refuse_event_advance", [])
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence(int.to_string(id))], "next", False),
    )
  assert bodies(db) == [#([int.to_string(id)], False)]
  assert store.close(db) == Ok(Nil)
}

pub fn a_full_inbox_keeps_cursor_and_dedup_unchanged_test() -> Nil {
  use gap <- albedo_property.run(6, qcheck.bool())
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,position,deliver,created_at) SELECT 'full-'||v,?,'outside','event','queued',v,'wait',0 FROM n",
      [sqlight.text(session)],
    )
  assert ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", gap),
    )
    == Error("the session's inbox is full")
  assert current(scope) == sub
  let assert Ok(_) = store_fixture.write(db, "DELETE FROM mail", [])
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", gap),
    )
  assert bodies(db) == [#(["a"], gap)]
  assert store.close(db) == Ok(Nil)
}

pub fn old_letter_replay_does_not_consume_an_undelivered_gap_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let unavailable =
    input.Inbox(..inbox.extension_inbox(), post_in: fn(_, _) { Ok(False) })
  let assert Ok(_) =
    ledger.accept(
      scope,
      unavailable,
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", True),
    )
  assert current(scope).truncated
  assert bodies(db) == []
  assert store.close(db) == Ok(Nil)
}

pub fn recent_ids_are_bounded_by_count_and_encoded_bytes_test() -> Nil {
  use size <- albedo_property.run(10, qcheck.bounded_int(100, 4000))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  list.each(numbers(4), fn(page) {
    let events =
      list.map(numbers(50), fn(n) {
        occurrence(int.to_string(page * 50 + n) <> string.repeat("x", size))
      })
    let assert Ok(_) =
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        current(scope),
        batch(events, int.to_string(page), False),
      )
    let assert Ok([seen]) =
      store_fixture.read(
        db,
        "SELECT seen FROM mcp_event_subscriptions",
        [],
        decode.field(0, decode.string, decode.success),
      )
    let assert Ok(ids) = json.parse(seen, decode.list(decode.string))
    assert list.length(ids) <= 128
    assert string.byte_size(seen) <= 16_384
    let assert Ok(last) = list.last(events)
    assert list.last(ids) == Ok(last.event_id)
    let before = bodies(db)
    // Older IDs in this same page have fallen out of the bounded history;
    // the stable inbox key still prevents a second letter for its replay.
    let assert Ok(_) =
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        current(scope),
        batch(events, int.to_string(page), True),
      )
    assert bodies(db) == before
    assert current(scope).truncated
  })
  assert store.close(db) == Ok(Nil)
}

pub fn failures_back_off_quota_and_pause_invalid_requests_test() -> Nil {
  use failures <- albedo_property.run(10, qcheck.bounded_int(1, 12))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  list.each(numbers(failures), fn(n) {
    let before = albedo_clock.system_ms()
    let assert Ok(_) =
      ledger.fail(scope, current(scope), client.Rejected(-32_025, "quota"))
    let sub = current(scope)
    assert sub.status == ledger.Active
    assert sub.failures == n
    assert sub.next_at >= before + 1000
    assert sub.next_at <= albedo_clock.system_ms() + 300_000
  })
  let assert Ok(_) =
    ledger.fail(scope, current(scope), client.Rejected(-32_602, "invalid"))
  assert current(scope).status == ledger.Paused
  assert store.close(db) == Ok(Nil)
}

pub fn bootstrap_gap_is_durable_and_bootstrap_occurrences_are_refused_test() -> Nil {
  use gap <- albedo_property.run(8, qcheck.bool())
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    ledger.create(
      scope,
      session,
      "server",
      "fingerprint",
      "changed",
      "{}",
      None,
      batch([], "start", gap),
      ledger.default_limits(),
    )
  assert sub.truncated == gap
  assert bodies(db) == []
  assert result.is_error(ledger.create(
    scope,
    session,
    "other",
    "fingerprint",
    "changed",
    "{}",
    None,
    batch([occurrence("bootstrap")], "start", False),
    ledger.default_limits(),
  ))
  let wrong = events_wire.Occurrence(..occurrence("bad"), name: "another")
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    sub,
    batch([wrong], "bad", gap),
  ))
  assert current(scope) == sub
  assert bodies(db) == []
  assert ledger.remove(scope, "another-session", sub.id) == Ok(False)
  assert store.close(db) == Ok(Nil)
}

pub fn arguments_and_replay_age_are_bounded_at_storage_admission_test() -> Nil {
  use #(size, age) <- albedo_property.run(
    20,
    qcheck.tuple2(
      qcheck.bounded_int(16_373, 16_380),
      qcheck.from_generators(qcheck.return(-1), [
        qcheck.return(0),
        qcheck.return(2_678_400_000),
        qcheck.return(2_678_400_001),
      ]),
    ),
  )
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let arguments = "{\"x\":\"" <> string.repeat("x", size) <> "\"}"
  let accepted =
    ledger.create(
      scope,
      session,
      "server",
      "fingerprint",
      "changed",
      arguments,
      Some(age),
      batch([], "start", False),
      ledger.default_limits(),
    )
  assert result.is_ok(accepted)
    == {
      string.byte_size(arguments) <= 16_384 && age >= 0 && age <= 2_678_400_000
    }
  assert store.close(db) == Ok(Nil)
}

/// Transfers write rows without ledger.create; the hard storage ceiling must
/// still refuse them rather than hiding a pair beyond the scheduler's limit.
pub fn transfer_style_inserts_cannot_exceed_hard_storage_bounds_test() -> Nil {
  let #(db, _) = open(":memory:")
  list.each(numbers(5), fn(n) {
    create_session(db, "capacity-" <> int.to_string(n))
  })
  let fill = fn(owner: String) {
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1024) INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) SELECT ?||'-'||v,?,'server','fingerprint','changed','{}',0,0 FROM n",
      [sqlight.text(owner), sqlight.text(owner)],
    )
  }
  assert fill("capacity-1") == Ok(Nil)
  let overflow = fn(owner: String) {
    store_fixture.write(
      db,
      "INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) VALUES('overflow',?,'server','fingerprint','changed','{}',0,0)",
      [sqlight.text(owner)],
    )
  }
  assert result.is_error(overflow("capacity-1"))
  list.each(["capacity-2", "capacity-3", "capacity-4"], fn(owner) {
    assert fill(owner) == Ok(Nil)
  })
  assert result.is_error(overflow("capacity-5"))
  assert store.close(db) == Ok(Nil)
}

/// A paused subscription could only come back through unsubscribe and
/// subscribe, which starts from a new cursor and loses what happened since.
pub fn resume_keeps_the_cursor_and_refuses_another_configuration_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([], "kept", False),
    )
  // An active subscription is answered as it is.
  assert ledger.resume(scope, session, sub.id, "fingerprint")
    == Ok(current(scope))
  let assert Ok(_) =
    ledger.fail(scope, current(scope), client.Unauthorized("sign in"))
  assert current(scope).status == ledger.Paused
  assert ledger.due_pairs(scope, albedo_clock.system_ms() + 3_600_000) == Ok([])
  assert result.is_error(ledger.resume(scope, session, sub.id, "another"))
  assert result.is_error(ledger.resume(scope, session, "missing", "fingerprint"))
  assert current(scope).status == ledger.Paused
  let assert Ok(resumed) = ledger.resume(scope, session, sub.id, "fingerprint")
  assert resumed == current(scope)
  assert resumed.status == ledger.Active
  assert resumed.cursor == Some("kept")
  assert resumed.failures == 0
  assert resumed.detail == None
  assert ledger.due_pairs(scope, albedo_clock.system_ms())
    == Ok([#(session, "server")])
  assert store.close(db) == Ok(Nil)
}

/// A closed session's subscriptions, paused ones included, held their daemon
/// capacity for good, and a reply to its last poll could still post.
pub fn an_ended_session_frees_its_capacity_and_takes_no_late_reply_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  create_session(db, "second")
  let limits = ledger.Limits(2, 2)
  let assert Ok(active) = subscribe(scope, session, "server", "{}", limits)
  let assert Ok(paused) =
    subscribe(scope, session, "server", "{\"id\":1}", limits)
  let assert Ok(_) = ledger.fail(scope, paused, client.Invalid("paused"))
  assert result.is_error(subscribe(scope, "second", "server", "{}", limits))
  assert ledger.sessions(scope) == Ok([session])
  assert ledger.end_session(scope, session) == Ok(2)
  assert ledger.list(scope, session) == Ok([])
  let assert Ok(_) = subscribe(scope, "second", "server", "{}", limits)
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    active,
    batch([occurrence("a")], "late", False),
  ))
  assert bodies(db) == []
  assert store.close(db) == Ok(Nil)
}

/// An event type without replay answers a null cursor, so there is no
/// position to have advanced past and its `truncated` is not a gap.
pub fn a_type_without_replay_reports_no_gap_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    ledger.create(
      scope,
      session,
      "server",
      "fingerprint",
      "changed",
      "{}",
      None,
      events_wire.Batch([], None, True, False, 10_000),
      ledger.default_limits(),
    )
  assert !sub.truncated
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      events_wire.Batch([occurrence("a")], None, True, False, 10_000),
    )
  assert bodies(db) == [#(["a"], False)]
  assert !current(scope).truncated
  assert store.close(db) == Ok(Nil)
}
