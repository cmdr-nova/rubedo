//// Channel subscriptions and what one pushed event becomes in a session's
//// inbox, through the real store and inbox.
////
//// Defects: an event posted to a session that never subscribed, that
//// unsubscribed, or that stopped taking MCP events; two events of one run
//// sharing an inbox key, so the second is stored as a repeat and lost; a
//// quiet window that never reaches the row or a zero window that still
//// holds; a session holding more subscriptions than it may. No test restarts
//// the daemon between posts: keys are random, not a counter, so none repeats
//// after a restart.

import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/transfer/transfers
import albedo_ext_mcp/channels_ledger as ledger
import albedo_model
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import sqlight

const session = "channel-session"

const body = "[mcp:fake chat_id=\"C1\"]\nhello from the channel"

fn open() -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  // Events reach only sessions where `mcp` is enabled.
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "channels",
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
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  #(db, scope)
}

/// Posts one event from `server` as the extension does.
fn post(
  scope: storage.Storage,
  server: String,
  debounce_ms: Int,
) -> Result(Bool, String) {
  ledger.post(
    scope,
    inbox.extension_inbox(),
    fn(connection, session) {
      selection.deliverable_in(scope, connection, session, "mcp")
    },
    session,
    server,
    body,
    debounce_ms,
  )
}

/// A posted event's row in `mail`, as the inbox keeps it.
type Row {
  Row(
    id: String,
    sender: String,
    kind: String,
    body: String,
    deliver: String,
    group: Option(String),
    held_until: Option(Int),
    created_at: Int,
  )
}

fn rows(db: store.Store) -> List(Row) {
  let assert Ok(read) =
    store_fixture.read(
      db,
      "SELECT id,sender_name,kind,body,deliver,key,held_until,created_at FROM mail WHERE recipient=? ORDER BY created_at,id",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use sender <- decode.field(1, decode.string)
        use kind <- decode.field(2, decode.string)
        use body <- decode.field(3, decode.string)
        use deliver <- decode.field(4, decode.string)
        use group <- decode.field(5, decode.optional(decode.string))
        use held_until <- decode.field(6, decode.optional(decode.int))
        use created_at <- decode.field(7, decode.int)
        decode.success(Row(
          id,
          sender,
          kind,
          body,
          deliver,
          group,
          held_until,
          created_at,
        ))
      },
    )
  read
}

pub fn an_event_reaches_only_a_session_that_subscribed_test() -> Nil {
  let #(db, scope) = open()
  assert post(scope, "fake", 1500) == Ok(False)
  let assert Ok(subscribed) = ledger.subscribe(scope, session, "fake")
  assert subscribed.status == ledger.Connecting
  // Subscribing again answers the one stored.
  assert ledger.subscribe(scope, session, "fake") == Ok(subscribed)
  assert ledger.pairs(scope) == Ok([#(session, "fake")])
  assert post(scope, "fake", 1500) == Ok(True)
  // Another server's event is not this subscription's.
  assert post(scope, "other", 1500) == Ok(False)
  let assert [row] = rows(db)
  assert row.sender == "mcp"
  assert row.kind == "event"
  assert row.body == body
  assert row.deliver == "wait"
  assert row.group == Some("mcp-channel:fake")
  // Held for the quiet window the posting transaction set, and no longer.
  let assert Some(held_until) = row.held_until
  assert held_until > row.created_at
  assert held_until <= row.created_at + 1500 + 10
  assert ledger.unsubscribe(scope, session, "fake") == Ok(True)
  assert ledger.unsubscribe(scope, session, "fake") == Ok(False)
  assert post(scope, "fake", 1500) == Ok(False)
  assert list.length(rows(db)) == 1
  assert store.close(db) == Ok(Nil)
}

/// Every event is stored under a key of its own: two hundred posts leave two
/// hundred rows.
pub fn every_event_is_stored_under_a_key_of_its_own_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, "fake")
  let posts =
    int.range(from: 0, to: 200, with: [], run: fn(posts, _) {
      [post(scope, "fake", 0), ..posts]
    })
  assert list.all(posts, fn(posted) { posted == Ok(True) })
  let stored = rows(db)
  assert list.length(stored) == 200
  assert set.size(set.from_list(list.map(stored, fn(row) { row.id }))) == 200
  // A zero window holds nothing.
  assert list.all(stored, fn(row) { row.held_until == None })
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_that_stopped_taking_mcp_events_gets_none_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, "fake")
  let assert Ok(_) = store_fixture.publish_defaults(db, [])
  assert post(scope, "fake", 0) == Ok(False)
  assert rows(db) == []
  // The subscription stays for when it opts in again.
  assert ledger.pairs(scope) == Ok([#(session, "fake")])
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_holds_a_bounded_number_of_subscriptions_test() -> Nil {
  let #(db, scope) = open()
  let names =
    int.range(from: 0, to: ledger.per_session, with: [], run: fn(names, n) {
      ["server-" <> int.to_string(n), ..names]
    })
  list.each(names, fn(name) {
    let assert Ok(_) = ledger.subscribe(scope, session, name)
  })
  let assert Error(_) = ledger.subscribe(scope, session, "one-more")
  // One it already holds is still answered at the limit.
  let assert [held, ..] = names
  let assert Ok(_) = ledger.subscribe(scope, session, held)
  assert store.close(db) == Ok(Nil)
}

/// A listener's report shows in the session's list, and ending the session
/// removes what it held.
pub fn a_report_shows_in_the_list_and_an_ended_session_holds_nothing_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, "fake")
  let why = Some("the server declared no claude/channel capability")
  assert ledger.report(scope, session, "fake", ledger.Unavailable, why)
    == Ok(Nil)
  let assert Ok([listed]) = ledger.list(scope, session)
  assert listed.status == ledger.Unavailable
  assert listed.detail == why
  assert ledger.end_session(scope, session) == Ok(Nil)
  assert ledger.list(scope, session) == Ok([])
  assert store.close(db) == Ok(Nil)
}
