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
import gleam/result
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

/// `count` deliveries of `hook` to `infra`, named `<prefix>-00001` on, and
/// with `lettered` as given.
fn deliveries(
  db: storage.Storage,
  hook: String,
  prefix: String,
  count: Int,
  lettered: Int,
) -> Nil {
  exec(
    db,
    "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<"
      <> int.to_string(count)
      <> ") INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256,lettered) SELECT '"
      <> prefix
      <> "-'||printf('%05d',n),'"
      <> hook
      <> "','outage','infra',x'7b7d','',"
      <> int.to_string(lettered)
      <> " FROM nums",
  )
}

/// A letter for each of `prefix`'s deliveries, delivered or not.
fn letters(db: storage.Storage, prefix: String, delivered: Bool) -> Nil {
  let at = case delivered {
    True -> "1000"
    False -> "NULL"
  }
  exec(
    db,
    "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at) SELECT id,'infra','outage','webhook','{}',0,"
      <> at
      <> " FROM webhook_deliveries WHERE id LIKE '"
      <> prefix
      <> "-%'",
  )
}

fn ids(receipts: List(webhooks.Receipt)) -> List(String) {
  list.map(receipts, fn(receipt) { receipt.id })
}

/// A page of a hook's pending or delivered receipts reads about the rows it
/// returns, not the hook's history: with ten thousand delivered receipts, a
/// pending page takes a few statements whether or not any are pending.
pub fn a_receipt_page_reads_a_page_not_the_history_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create(db, webhooks.Human, "infra", "outage", None)
  deliveries(db, hook.id, "a", 10_000, 1)
  letters(db, "a", True)
  let #(statements, found) =
    counted(db, fn() { webhooks.receipts(db, hook.id, "pending", "", 50) })
  found |> should.equal(Ok([]))
  { statements <= 3 } |> should.be_true

  deliveries(db, hook.id, "b", 3, 1)
  letters(db, "b", False)
  let #(statements, found) =
    counted(db, fn() { webhooks.receipts(db, hook.id, "pending", "", 50) })
  found
  |> result.map(ids)
  |> should.equal(Ok(["b-00001", "b-00002", "b-00003"]))
  { statements <= 3 } |> should.be_true

  let #(statements, found) =
    counted(db, fn() { webhooks.receipts(db, hook.id, "delivered", "", 50) })
  let assert Ok(delivered) = found
  list.length(delivered) |> should.equal(50)
  list.all(delivered, fn(receipt) { receipt.delivered_at != None })
  |> should.be_true
  { statements <= 3 } |> should.be_true
  store.close(storage.ledger(db))
}

/// Deliveries from before the inbox become letters at startup. The check
/// reads a page at a time and marks what it checked, so it posts only the
/// waiting deliveries that have no letter, and a later startup reads none
/// of the history again.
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
  letters(db, "new", True)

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

  // The next startup reads no checked delivery, even one whose letter is
  // gone since.
  exec(db, "DELETE FROM mail WHERE id LIKE 'waiting-%'")
  let #(again, migrated) =
    counted(db, fn() { webhooks.initialise(db, mail.inbox()) })
  migrated |> should.equal(Ok(Nil))
  { again < 20 } |> should.be_true
  let assert Ok([0]) =
    storage.query(db, fn(connection) {
      sqlight.query(
        "SELECT count(*) FROM mail WHERE id LIKE 'waiting-%'",
        connection,
        [],
        decode.field(0, decode.int, decode.success),
      )
    })
  store.close(storage.ledger(db))
}
