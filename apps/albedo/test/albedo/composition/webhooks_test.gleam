//// A full inbox must reject new webhook deliveries rather than silently lose mail.

import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_ext_webhooks/ledger as webhooks
import albedo_ext_webhooks/transfer as webhooks_transfer
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer
import gleam/bit_array
import gleam/crypto
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

fn sign(body: BitArray, secret: String) -> String {
  let mac = crypto.hmac(body, crypto.Sha256, bit_array.from_string(secret))
  "sha256=" <> string.lowercase(bit_array.base16_encode(mac))
}

fn headers(signature: String) -> List(#(String, String)) {
  [#("x-albedo-signature", signature)]
}

fn database() -> storage.Storage {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('infra'),('other');",
      core_store.tables(),
    )
  let db = storage.new(db, "webhooks", webhooks.tables)
  let assert Ok(Nil) = webhooks.initialise(db, inbox.extension_inbox())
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
    inbox.extension_inbox(),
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
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Statements the store runs while `run` runs, counted by tracing calls of
/// `sqlight:query/4` in the store's own process. An in-memory store runs
/// every query, read or write, in that process.
fn counted(db: storage.Storage, run: fn() -> a) -> #(Int, a) {
  let owner = storage.owner(db)
  let query = #(atom.create("sqlight"), atom.create("query"), 4)
  trace_pattern(query, True, [Local])
  trace(owner, True, [Call])
  let result = run()
  trace(owner, False, [Call])
  trace_pattern(query, False, [Local])
  // Every trace message the owner sent is in the mailbox once this arrives.
  let ref = trace_delivered(owner)
  let delivered =
    process.new_selector()
    |> process.select_record(atom.create("trace_delivered"), 2, fn(message) {
      decode.run(message, decode.at([2], decode.dynamic)) == Ok(ref)
    })
  await_delivered(delivered)
  // Trace patterns are VM-wide. Other tests can trace additional functions
  // on this process, so count only its calls to sqlight:query/4.
  let calls =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 3, fn(message) {
      decode.run(message, {
        use event <- decode.field(2, decode.dynamic)
        use module <- decode.subfield([3, 0], decode.dynamic)
        use function <- decode.subfield([3, 1], decode.dynamic)
        decode.success(#(event, module, function))
      })
      == Ok(#(
        atom.to_dynamic(atom.create("call")),
        atom.to_dynamic(query.0),
        atom.to_dynamic(query.1),
      ))
    })
  #(drain_calls(calls, 0), result)
}

fn await_delivered(delivered: process.Selector(Bool)) -> Nil {
  case process.selector_receive_forever(delivered) {
    True -> Nil
    False -> await_delivered(delivered)
  }
}

/// The `sqlight:query/4` calls among the trace messages already received,
/// discarding the rest.
fn drain_calls(calls: process.Selector(Bool), count: Int) -> Int {
  case process.selector_receive(calls, 0) {
    Ok(True) -> drain_calls(calls, count + 1)
    Ok(False) -> drain_calls(calls, count)
    Error(Nil) -> count
  }
}

type PatternFlag {
  Local
}

/// With no `{tracer, _}` flag, the calling process receives the messages.
type TraceFlag {
  Call
}

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern(
  function: #(atom.Atom, atom.Atom, Int),
  enable: Bool,
  flags: List(PatternFlag),
) -> Int

@external(erlang, "erlang", "trace")
fn trace(pid: process.Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "trace_delivered")
fn trace_delivered(pid: process.Pid) -> dynamic.Dynamic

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

/// `count` deliveries of `hook` to `infra`, named `<prefix>-00001` on.
fn deliveries(
  db: storage.Storage,
  hook: String,
  prefix: String,
  count: Int,
) -> Nil {
  exec(
    db,
    "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<"
      <> int.to_string(count)
      <> ") INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256) SELECT '"
      <> prefix
      <> "-'||printf('%05d',n),'"
      <> hook
      <> "','outage','infra',x'7b7d','' FROM nums",
  )
}

/// What became of a delivery's letter.
type Fate {
  Waiting
  Delivered
  Dropped
}

/// A letter for each of `prefix`'s deliveries, filed under its hook as
/// `accept` files one when `filed`, and unfiled as an older daemon posted
/// it otherwise.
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
    True -> "'webhook:'||hook"
    False -> "NULL"
  }
  exec(
    db,
    "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at,dropped_at,key) SELECT id,'infra','outage','webhook','{}',0,"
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
  deliveries(db, busy.id, "a", 10_000)
  letters(db, "a", Delivered, True)
  deliveries(db, busy.id, "d", 10_000)
  letters(db, "d", Dropped, True)
  // From before the inbox: delivered, with no letter.
  deliveries(db, busy.id, "z", 3)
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

  deliveries(db, quiet.id, "q", 3)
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
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Overview reads share one queue lookup across every hook.
pub fn management_overviews_batch_queue_reads_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(busy, _)) =
    webhooks.create(db, webhooks.Human, "infra", "busy", None)
  let assert Ok(webhooks.Provisioned(quiet, _)) =
    webhooks.create(db, webhooks.Human, "infra", "quiet", None)
  let assert Ok(webhooks.Provisioned(other, _)) =
    webhooks.create(db, webhooks.Human, "other", "another-session", None)
  deliveries(db, busy.id, "b", 2)
  letters(db, "b", Waiting, True)
  exec(
    db,
    "UPDATE mail SET last_error=CASE id WHEN 'b-00001' THEN 'older' ELSE 'newest' END WHERE id LIKE 'b-%'",
  )
  let busy_overview = webhooks.Overview(busy, 2, Some("newest"))

  let #(statements, overview) =
    counted(db, fn() { webhooks.management_overview(db, "infra") })
  assert statements == 4
  overview
  |> should.equal(
    Ok(#(
      [
        busy_overview,
        webhooks.Overview(quiet, 0, None),
        webhooks.Overview(other, 0, None),
      ],
      False,
    )),
  )

  let #(statements, overview) =
    counted(db, fn() {
      storage.snapshot(db, fn(connection) {
        use hook <- result.try(webhooks.find_in(connection, busy.id))
        webhooks.overview_in(db, connection, hook)
      })
    })
  assert statements == 3
  overview |> should.equal(Ok(busy_overview))
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// The deliveries an older daemon left: delivered before its inbox
/// existed, waiting since before it, and posted unfiled, ten thousand of
/// the first.
fn older(db: storage.Storage, hook: String) -> Nil {
  deliveries(db, hook, "old", 10_000)
  exec(
    db,
    "UPDATE webhook_deliveries SET delivered_at='2026-01-01T00:00:00.000Z' WHERE id LIKE 'old-%'",
  )
  deliveries(db, hook, "waiting", 2)
  deliveries(db, hook, "new", 10)
  letters(db, "new", Delivered, False)
}

/// Every pending and delivered receipt of `hook` shows, from its first page.
fn shown(db: storage.Storage, hook: String) -> Nil {
  let assert Ok(pending) =
    webhooks.receipts(db, hook, "pending", "", 50) |> result.map(ids)
  pending |> should.equal(["waiting-00001", "waiting-00002"])
  let assert Ok(delivered) =
    webhooks.receipts(db, hook, "delivered", "", 50) |> result.map(ids)
  // The ten filed letters sort before the deliveries from before the inbox.
  list.take(delivered, 10)
  |> list.all(string.starts_with(_, "new-"))
  |> should.be_true
  list.length(delivered) |> should.equal(50)
}

/// A daemon upgrading from one that posted letters unfiled gives each
/// delivery the filed letter `accept` gives a new one, once: a page at a
/// time, and on no later startup.
pub fn an_upgrade_files_each_delivery_once_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create(db, webhooks.Human, "infra", "outage", None)
  older(db, hook.id)
  // The home has not upgraded yet.
  exec(db, "DELETE FROM webhook_upgrades")

  let #(first, migrated) =
    counted(db, fn() { webhooks.initialise(db, inbox.extension_inbox()) })
  migrated |> should.equal(Ok(Nil))
  // A page of 500 at a time, not a statement per delivery.
  { first < 200 } |> should.be_true
  ints(db, "SELECT count(*) FROM mail WHERE id LIKE 'old-%'")
  |> should.equal([0])
  shown(db, hook.id)

  // The next startup reads none of the history again.
  let #(again, migrated) =
    counted(db, fn() { webhooks.initialise(db, inbox.extension_inbox()) })
  migrated |> should.equal(Ok(Nil))
  { again < 10 } |> should.be_true
  // Each delivery that waited without a letter has exactly one now.
  ints(db, "SELECT count(*) FROM mail WHERE id LIKE 'waiting-%'")
  |> should.equal([2])
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Sessions an import brings from an older daemon are settled as the import
/// goes live, through the transfer adapter, so their receipts show at once.
pub fn an_import_settles_its_sessions_deliveries_test() -> Nil {
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create(db, webhooks.Human, "infra", "outage", None)
  older(db, hook.id)
  webhooks.receipts(db, hook.id, "pending", "", 50)
  |> should.equal(Ok([]))
  let adapter = webhooks_transfer.adapter()
  let #(statements, settled) =
    counted(db, fn() {
      storage.query(db, fn(connection) {
        adapter.activate(
          transfer.Activation(["infra"], inbox.extension_inbox(), db),
          connection,
        )
      })
    })
  settled |> should.equal(Ok(Nil))
  { statements < 200 } |> should.be_true
  shown(db, hook.id)
  assert store.close(storage.ledger(db)) == Ok(Nil)
}
