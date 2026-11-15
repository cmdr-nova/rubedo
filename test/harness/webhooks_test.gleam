//// A full inbox must reject new webhook deliveries rather than silently lose mail.

import albedo/daemon/mail
import albedo/harness/extensions/webhooks/ledger as webhooks
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/option.{None}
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
