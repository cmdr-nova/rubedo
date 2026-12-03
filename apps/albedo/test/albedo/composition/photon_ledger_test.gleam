//// The Photon outbound send ledger against a model over generated histories of
//// keyed sends, unkeyed sends, receipts, refusals, offline checks, and session
//// cleanup across two pairings.
////
//// Defects: a keyed send authorized twice while pending or already sent, a
//// different text accepted under an existing key, a definite refusal failing
//// to release a pending reservation, a refusal deleting an already-sent row,
//// an offline check missing a stored receipt or returning another key's, an
//// unkeyed send colliding with a keyed send or reusing a client id, cleanup
//// touching another session, or an inactive/moved session reserving a send.
//// The ledger is a store owner, so an in-memory store is the cheapest tier.

import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_property
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string
import gleeunit/should
import qcheck.{type Generator}

type KeyName {
  Slot(Int)
  /// Looks like an internal auto-generated send key to prove prefixes stay apart.
  AutoPrefixed(Int)
}

type Op {
  ReserveKeyed(pair: Int, key: KeyName, text: Int)
  ReserveUnkeyed(pair: Int, text: Int)
  RecordSent(pair: Int, key: KeyName, receipt: Int)
  ReleaseRefused(pair: Int, key: KeyName)
  OfflineCheck(pair: Int, key: KeyName, text: Int)
  Forget(pair: Int)
}

type Entry {
  Pending(send_key: String, text: String)
  Sent(send_key: String, text: String, receipt: String)
}

type Model {
  Model(
    entries: Dict(#(Int, String), Entry),
    seen_send_keys: Set(String),
    seen_client_ids: Set(String),
  )
}

fn pair_for(index: Int) -> Pair {
  case index {
    0 -> Pair("s1", "spectrum:p1", "+15550101111")
    _ -> Pair("s2", "spectrum:p2", "+15550102222")
  }
}

fn key_text(name: KeyName) -> String {
  case name {
    Slot(n) -> "k" <> int.to_string(n)
    AutoPrefixed(n) -> "auto:" <> int.to_string(n)
  }
}

fn body_text(n: Int) -> String {
  "alert-" <> int.to_string(n)
}

fn receipt_text(n: Int) -> String {
  "spc-sent-" <> int.to_string(n)
}

fn pair_gen() -> Generator(Int) {
  qcheck.from_weighted_generators(#(3, qcheck.return(0)), [
    #(1, qcheck.return(1)),
  ])
}

fn key_gen() -> Generator(KeyName) {
  qcheck.from_weighted_generators(
    #(4, qcheck.map(qcheck.bounded_int(0, 3), Slot)),
    [#(1, qcheck.map(qcheck.bounded_int(0, 1), AutoPrefixed))],
  )
}

fn op_gen() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map3(pair_gen(), key_gen(), qcheck.bounded_int(0, 2), ReserveKeyed),
    ),
    [
      #(3, qcheck.map2(pair_gen(), qcheck.bounded_int(0, 2), ReserveUnkeyed)),
      #(
        4,
        qcheck.map3(pair_gen(), key_gen(), qcheck.bounded_int(0, 9), RecordSent),
      ),
      #(3, qcheck.map2(pair_gen(), key_gen(), ReleaseRefused)),
      #(
        4,
        qcheck.map3(
          pair_gen(),
          key_gen(),
          qcheck.bounded_int(0, 2),
          OfflineCheck,
        ),
      ),
      #(1, qcheck.map(pair_gen(), Forget)),
    ],
  )
}

fn open_store() -> #(store.Store, storage.Storage) {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, stage TEXT NOT NULL DEFAULT 'idle', moved TEXT);"
        <> "INSERT INTO sessions(id, stage, moved) VALUES"
        <> "('s1', 'idle', NULL), ('s2', 'idle', NULL),"
        <> "('moved', 'idle', 'other-daemon'), ('importing', 'importing', NULL);",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "photon", ledger.tables)
  let assert Ok(Nil) = ledger.initialise(db, inbox.extension_inbox())
  #(ledger_store, db)
}

pub fn outbound_send_ledger_matches_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(
    60,
    qcheck.generic_list(op_gen(), qcheck.bounded_int(1, 50)),
  )
  let #(ledger_store, db) = open_store()
  let _ =
    list.fold(ops, Model(dict.new(), set.new(), set.new()), fn(model, op) {
      step(db, model, op)
    })
  assert store.close(ledger_store) == Ok(Nil)
}

fn step(db: storage.Storage, model: Model, op: Op) -> Model {
  case op {
    ReserveKeyed(pair_id, key_name, text_id) -> {
      let pair = pair_for(pair_id)
      let key = key_text(key_name)
      let text = body_text(text_id)
      let actual = ledger.reserve_send(db, pair, Some(key), text)
      case dict.get(model.entries, #(pair_id, key)) {
        Error(Nil) -> {
          let assert Ok(ledger.SendMessage(send_key, client_id)) = actual
          assert !set.contains(model.seen_client_ids, client_id)
          Model(
            entries: dict.insert(
              model.entries,
              #(pair_id, key),
              Pending(send_key, text),
            ),
            seen_send_keys: set.insert(model.seen_send_keys, send_key),
            seen_client_ids: set.insert(model.seen_client_ids, client_id),
          )
        }
        Ok(Pending(_, prior)) if prior == text -> {
          let assert Error(_) = actual
          model
        }
        Ok(Pending(_, _)) -> {
          let assert Error(_) = actual
          model
        }
        Ok(Sent(_, prior, receipt)) if prior == text -> {
          let assert Ok(ledger.SendAlreadySent(got)) = actual
          got |> should.equal(receipt)
          model
        }
        Ok(Sent(_, _, _)) -> {
          let assert Error(_) = actual
          model
        }
      }
    }
    ReserveUnkeyed(pair_id, text_id) -> {
      let pair = pair_for(pair_id)
      let text = body_text(text_id)
      let assert Ok(ledger.SendMessage(send_key, client_id)) =
        ledger.reserve_send(db, pair, None, text)
      assert !set.contains(model.seen_send_keys, send_key)
      assert !set.contains(model.seen_client_ids, client_id)
      Model(
        ..model,
        seen_send_keys: set.insert(model.seen_send_keys, send_key),
        seen_client_ids: set.insert(model.seen_client_ids, client_id),
      )
    }
    RecordSent(pair_id, key_name, receipt_id) -> {
      let pair = pair_for(pair_id)
      let key = key_text(key_name)
      case dict.get(model.entries, #(pair_id, key)) {
        Ok(Pending(send_key, text)) -> {
          let receipt = receipt_text(receipt_id)
          ledger.record_send_sent(db, pair, send_key, receipt)
          |> should.equal(Ok(receipt))
          Model(
            ..model,
            entries: dict.insert(
              model.entries,
              #(pair_id, key),
              Sent(send_key, text, receipt),
            ),
          )
        }
        _ -> model
      }
    }
    ReleaseRefused(pair_id, key_name) -> {
      let pair = pair_for(pair_id)
      let key = key_text(key_name)
      case dict.get(model.entries, #(pair_id, key)) {
        Ok(Pending(send_key, _)) -> {
          ledger.release_refused_send(db, pair, send_key)
          |> should.equal(Ok(Nil))
          Model(..model, entries: dict.delete(model.entries, #(pair_id, key)))
        }
        Ok(Sent(send_key, _, _)) -> {
          // A refusal cleanup must never erase a committed receipt.
          ledger.release_refused_send(db, pair, send_key)
          |> should.equal(Ok(Nil))
          model
        }
        Error(Nil) -> model
      }
    }
    OfflineCheck(pair_id, key_name, text_id) -> {
      let pair = pair_for(pair_id)
      let key = key_text(key_name)
      let text = body_text(text_id)
      let actual =
        ledger.offline_send_receipt(db, pair, key, text, "disconnected")
      case dict.get(model.entries, #(pair_id, key)) {
        Error(Nil) -> actual |> should.equal(Error("disconnected"))
        Ok(Sent(_, prior, receipt)) if prior == text ->
          actual |> should.equal(Ok(receipt))
        Ok(_) -> {
          let assert Error(reason) = actual
          assert reason != "disconnected"
        }
      }
      model
    }
    Forget(pair_id) -> {
      let pair = pair_for(pair_id)
      let assert Ok(Nil) = storage.writing(db, ledger.forget(_, pair.session))
      let kept =
        dict.filter(model.entries, fn(entry_key, _) { entry_key.0 != pair_id })
      Model(..model, entries: kept)
    }
  }
}

/// Repeating `photon.reply` with different text on one incoming message must
/// tell the caller to use `photon.send(text)` instead of leaving it stuck.
pub fn duplicate_reply_refusal_names_photon_send_test() -> Nil {
  let #(ledger_store, db) = open_store()
  let pair = pair_for(0)
  let assert Ok(Nil) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      1,
      Some(ledger.Text("incoming-1", "hello", [])),
    )
  let assert Ok(ledger.Send) =
    ledger.reserve_reply(db, pair, "incoming-1", "first answer")
  let assert Ok("sent-1") = ledger.record_sent(db, pair, "incoming-1", "sent-1")
  let assert Error(reason) =
    ledger.reserve_reply(db, pair, "incoming-1", "second answer")
  assert string.contains(reason, "photon.send")
  assert store.close(ledger_store) == Ok(Nil)
}

/// Moved, importing, and missing sessions cannot reserve outbound sends.
pub fn inactive_sessions_cannot_reserve_outbound_sends_test() -> Nil {
  let #(ledger_store, db) = open_store()
  list.each(["moved", "importing", "missing"], fn(session_id) {
    let pair = Pair(session_id, "spectrum:p1", "+15550101111")
    let assert Error(_) =
      ledger.reserve_send(db, pair, Some("alert-1"), "hello")
    let assert Error(_) = ledger.reserve_send(db, pair, None, "hello")
  })
  assert store.close(ledger_store) == Ok(Nil)
}
