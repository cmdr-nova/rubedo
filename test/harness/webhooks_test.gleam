//// A full inbox must reject new webhook deliveries rather than silently lose mail.

import albedo/daemon/mail
import albedo/harness/extensions/webhooks/ledger as webhooks
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should
import sqlight

@external(erlang, "albedo_webhooks_test_support", "sign")
fn sign(body: BitArray, secret: String) -> String

fn headers(signature: String) -> List(#(String, String)) {
  [#("x-albedo-signature", signature)]
}

fn database() -> storage.Storage {
  let assert Ok(db) =
    store.start(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('infra'),('other');",
    )
  let db = storage.new(db, "webhooks", webhooks.tables)
  let assert Ok(Nil) = webhooks.initialise(db, mail.inbox())
  db
}

pub fn full_inbox_refuses_new_delivery_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, key)) =
    webhooks.create(db, webhooks.Human, "infra", "outage", None)
  storage.query(db, fn(connection) {
    sqlight.query(
      "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,created_at) SELECT 'seed-'||n,'infra','outage','webhook','x',0 FROM nums",
      connection,
      [],
      decode.dynamic,
    )
  })
  |> should.be_ok
  let body = bit_array.from_string("outage")
  webhooks.accept(
    db,
    mail.inbox(),
    hook.id,
    headers(sign(body, key)),
    body,
    None,
  )
  |> should.equal(Error(webhooks.Overloaded))
  // The refused delivery left no half behind.
  storage.query(db, fn(connection) {
    sqlight.query(
      "SELECT count(*) FROM webhook_deliveries",
      connection,
      [],
      decode.field(0, decode.int, decode.success),
    )
  })
  |> should.equal(Ok([0]))
  store.close(storage.ledger(db))
}

@external(erlang, "albedo_query_count_support", "count")
fn count_queries(owner: process.Pid, run: fn() -> a) -> #(Int, a)

/// Statements the store runs while `run` runs.
fn counted(db: storage.Storage, run: fn() -> a) -> #(Int, a) {
  count_queries(storage.owner(db), run)
}

fn exec(db: storage.Storage, sql: String) -> Nil {
  let assert Ok(_) =
    storage.query(db, fn(connection) {
      sqlight.query(sql, connection, [], decode.dynamic)
    })
  Nil
}

fn ints(db: storage.Storage, sql: String) -> List(Int) {
  let assert Ok(found) =
    storage.query(db, fn(connection) {
      sqlight.query(
        sql,
        connection,
        [],
        decode.field(0, decode.int, decode.success),
      )
    })
  found
}

/// `count` deliveries of `hook` to `infra`, named `<prefix>-00001` on, and
/// with `filed` as given.
fn deliveries(
  db: storage.Storage,
  hook: String,
  prefix: String,
  count: Int,
  filed: Int,
) -> Nil {
  exec(
    db,
    "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<"
      <> int.to_string(count)
      <> ") INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256,filed) SELECT '"
      <> prefix
      <> "-'||printf('%05d',n),'"
      <> hook
      <> "','outage','infra',x'7b7d','',"
      <> int.to_string(filed)
      <> " FROM nums",
  )
}

/// What became of a delivery's letter.
type Fate {
  Waiting
  Delivered
  Dropped
}

/// A letter for each of `prefix`'s deliveries, filed under its hook when
/// `filed`.
fn letters(
  db: storage.Storage,
  prefix: String,
  fate: Fate,
  filed: Bool,
) -> Nil {
  let #(delivered, dropped) = case fate {
    Waiting -> #("NULL", "NULL")
    Delivered -> #("1000", "NULL")
    Dropped -> #("NULL", "1000")
  }
  let under = case filed {
    True -> "hook"
    False -> "NULL"
  }
  exec(
    db,
    "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at,dropped_at,filed) SELECT id,'infra','outage','webhook','{}',0,"
      <> delivered
      <> ","
      <> dropped
      <> ","
      <> under
      <> " FROM webhook_deliveries WHERE id LIKE '"
      <> prefix
      <> "-%'",
  )
}

fn ids(receipts: List(webhooks.Receipt)) -> List(String) {
  list.map(receipts, fn(receipt) { receipt.id })
}

fn page(
  db: storage.Storage,
  hook: String,
  state: String,
) -> #(Int, List(String)) {
  let #(statements, found) =
    counted(db, fn() { webhooks.receipts(db, hook, state, "", 50) })
  let assert Ok(found) = found
  #(statements, ids(found))
}

/// A page of a hook's pending or delivered receipts reads about the rows it
/// returns, not the hook's or its session's history: ten thousand delivered
/// receipts, and ten thousand whose letters were dropped, cost every page a
/// few statements. A dropped letter was never delivered, so its delivery
/// stays pending.
pub fn a_receipt_page_reads_a_page_not_the_history_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(busy, _)) =
    webhooks.create(db, webhooks.Human, "infra", "busy", None)
  let assert Ok(webhooks.Provisioned(quiet, _)) =
    webhooks.create(db, webhooks.Human, "infra", "quiet", None)
  deliveries(db, busy.id, "a", 10_000, 1)
  letters(db, "a", Delivered, True)
  deliveries(db, busy.id, "d", 10_000, 1)
  letters(db, "d", Dropped, True)
  // From before the inbox: delivered, with no letter.
  deliveries(db, busy.id, "z", 3, 1)
  exec(
    db,
    "UPDATE webhook_deliveries SET delivered_at='2026-01-01T00:00:00.000Z' WHERE id LIKE 'z-%'",
  )

  // Another hook of the same session reads none of those letters.
  let #(statements, found) = page(db, quiet.id, "pending")
  found |> should.equal([])
  { statements <= 3 } |> should.be_true
  let #(statements, found) = page(db, quiet.id, "delivered")
  found |> should.equal([])
  { statements <= 3 } |> should.be_true

  deliveries(db, quiet.id, "q", 3, 1)
  letters(db, "q", Waiting, True)
  let #(statements, found) = page(db, quiet.id, "pending")
  found |> should.equal(["q-00001", "q-00002", "q-00003"])
  { statements <= 3 } |> should.be_true

  // The dropped deliveries are the busy hook's pending ones.
  let #(statements, found) = page(db, busy.id, "pending")
  list.length(found) |> should.equal(50)
  list.all(found, string.starts_with(_, "d-")) |> should.be_true
  { statements <= 3 } |> should.be_true

  // Delivered pages pass over the dropped ones without reading them, and
  // merge in the deliveries from before the inbox in id order.
  let #(statements, found) = page(db, busy.id, "delivered")
  list.length(found) |> should.equal(50)
  list.all(found, string.starts_with(_, "a-")) |> should.be_true
  { statements <= 3 } |> should.be_true
  let assert Ok(last) =
    counted(db, fn() {
      webhooks.receipts(db, busy.id, "delivered", "a-09999", 50)
    }).1
  ids(last) |> should.equal(["a-10000", "z-00001", "z-00002", "z-00003"])
  store.close(storage.ledger(db))
}

/// Deliveries from before the inbox become letters at startup, filed under
/// their hook, and letters posted before letters were filed are filed. The
/// check reads a page at a time and marks what it checked, so a later
/// startup reads none of the history again.
pub fn startup_checks_each_delivery_for_its_letter_once_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create(db, webhooks.Human, "infra", "outage", None)
  // Delivered before the inbox, waiting before the inbox, and lettered.
  deliveries(db, hook.id, "old", 10_000, 0)
  exec(
    db,
    "UPDATE webhook_deliveries SET delivered_at='2026-01-01T00:00:00.000Z' WHERE id LIKE 'old-%'",
  )
  deliveries(db, hook.id, "waiting", 2, 0)
  deliveries(db, hook.id, "new", 10, 0)
  letters(db, "new", Delivered, False)

  let #(first, migrated) =
    counted(db, fn() { webhooks.initialise(db, mail.inbox()) })
  migrated |> should.equal(Ok(Nil))
  // A page of 500 at a time, not a statement per delivery.
  { first < 200 } |> should.be_true
  let assert Ok(posted) =
    storage.query(db, fn(connection) {
      sqlight.query(
        "SELECT id FROM mail WHERE id LIKE 'waiting-%' OR id LIKE 'old-%' ORDER BY id",
        connection,
        [],
        decode.field(0, decode.string, decode.success),
      )
    })
  posted |> should.equal(["waiting-00001", "waiting-00002"])
  ints(db, "SELECT count(*) FROM mail WHERE filed='" <> hook.id <> "'")
  |> should.equal([12])

  // The next startup reads no checked delivery, even one whose letter is
  // gone since.
  exec(db, "DELETE FROM mail WHERE id LIKE 'waiting-%'")
  let #(again, migrated) =
    counted(db, fn() { webhooks.initialise(db, mail.inbox()) })
  migrated |> should.equal(Ok(Nil))
  { again < 20 } |> should.be_true
  ints(db, "SELECT count(*) FROM mail WHERE id LIKE 'waiting-%'")
  |> should.equal([0])
  store.close(storage.ledger(db))
}
